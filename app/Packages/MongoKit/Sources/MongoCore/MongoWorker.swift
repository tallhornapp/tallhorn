import BSONCore
import CMongo
import Foundation
import SuiteCore
import Synchronization

/// The shared `mongoc_client_pool_t`. libmongoc's pool is thread-safe; everything popped from it is not.
///
/// A pop never blocks (`mongoc_client_pool_pop` waits forever on a full pool): a full pool is an error. Once closed,
/// nothing more is popped, so no worker can reach the pool after it's destroyed.
// @unchecked Sendable: `pointer` is only passed to libmongoc's thread-safe pool functions, and pops happen under
// `isClosed`'s lock, so none can start after `close()`. `watcher` is an immutable reference released exactly once, in
// `destroy()` after `mongoc_client_pool_destroy` (which `isClosed` makes happen once), when no monitor can call it.
final class PoolHandle: @unchecked Sendable {
    private let pointer: OpaquePointer
    private let isClosed = Mutex(false)
    /// libmongoc's monitor threads call the watcher until the pool is destroyed: held until then.
    private let watcher: Unmanaged<TopologyWatcher>?

    init(_ pointer: OpaquePointer, watcher: Unmanaged<TopologyWatcher>? = nil) {
        self.pointer = pointer
        self.watcher = watcher
    }

    /// A client for the calling thread's exclusive use. Throws `CancellationError` once the pool is closed.
    func pop() throws -> OpaquePointer {
        var client: OpaquePointer?
        let isOpen = isClosed.withLock { closed in
            guard !closed else { return false }
            client = mongoc_client_pool_try_pop(pointer)
            return true
        }
        guard isOpen else { throw CancellationError() }
        guard let client else { throw MongoError.poolExhausted }
        return client
    }

    func push(_ client: OpaquePointer) {
        mongoc_client_pool_push(pointer, client)
    }

    /// Refuses every later `pop`.
    func close() {
        isClosed.withLock { $0 = true }
    }

    /// Joins libmongoc's monitor threads. Only after every popped client is back.
    func destroy() {
        mongoc_client_pool_destroy(pointer)
        // No monitor thread is left to call the watcher.
        watcher?.release()
    }
}

/// A server cursor held by one `MongoWorker`.
public struct CursorToken: Sendable, Hashable {
    let id: Int
}

/// Per-operation limits (cancellation layers 1–2, docs/ARCHITECTURE.md §4.5).
public struct OperationOptions: Sendable, Hashable {
    /// Server-side time limit; 0 (or less) means none. The client-side socket timeout is this plus `socketGraceMS`,
    /// or none at all.
    public var maxTimeMS: Int32
    /// Tags the operation so it can be found in `$currentOp` (to kill it on cancel) and in the profiler.
    /// Unique per operation by default.
    public var comment: String

    public init(maxTimeMS: Int32 = 60_000, comment: String = OperationOptions.uniqueComment()) {
        self.maxTimeMS = maxTimeMS
        self.comment = comment
    }

    static let socketGraceMS: Int32 = 5_000

    /// `tallhorn:<uuid>`.
    public static func uniqueComment(prefix: String = "tallhorn") -> String {
        "\(prefix):\(UUID().uuidString.lowercased())"
    }

    /// libmongoc's socket timeout for "wait as long as it takes". (0 means "don't wait at all" to its streams.)
    static let unlimitedSocketTimeoutMS: Int32 = -1

    /// The socket timeout for this operation: its time limit plus a grace period, or unlimited when it has none. An
    /// index build can run for hours: the connection's own timeout (5 minutes by default) would report the server
    /// unreachable while it goes on building. TCP keepalive (on in libmongoc) still notices a server that's gone.
    var socketTimeoutMS: Int32 {
        guard maxTimeMS > 0 else { return Self.unlimitedSocketTimeoutMS }
        let (sum, overflow) = maxTimeMS.addingReportingOverflow(Self.socketGraceMS)
        return overflow ? .max : sum
    }
}

/// One libmongoc client on one dedicated thread.
///
/// Every method is synchronous inside the actor: a single uninterrupted stretch of C calls on the worker's thread,
/// with results copied out as `Sendable` values before returning. Cursors never leave the worker.
public actor MongoWorker {
    public nonisolated let name: String
    private let executor: ThreadExecutor
    private let pool: PoolHandle
    private var client: OpaquePointer?
    private var isShutDown = false
    /// The URI's `socketTimeoutMS` (or libmongoc's default), restored after every operation.
    private let socketTimeoutMS: Int32

    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    init(name: String, pool: PoolHandle, socketTimeoutMS: Int32) {
        self.name = name
        self.pool = pool
        self.socketTimeoutMS = socketTimeoutMS
        self.executor = ThreadExecutor(name: "app.tallhorn.mongo.\(name)")
    }

    /// The worker's client, popped from the pool on this thread the first time it's needed.
    private func currentClient() throws -> OpaquePointer {
        if let client { return client }
        guard !isShutDown else { throw CancellationError() }
        let popped = try pool.pop()
        client = popped
        return popped
    }

    /// Runs `body` with a socket timeout matching `options`, restoring the default afterwards.
    ///
    /// Nothing is sent for a task that's been cancelled: work waits here behind whatever the worker is doing (a long
    /// index build, a slow aggregation), and a write cancelled meanwhile must not reach the server once it's free,
    /// after the app has already said "cancelled". The check runs on the worker's thread, right before the C calls.
    ///
    /// `sends: false` is for reading what a command already returned (a `$out`/`$merge` reply): nothing goes out, and a
    /// cancel then mustn't make a write that ran read as one that never did.
    private func withTimeout<R>(
        _ options: OperationOptions, sends: Bool = true, _ body: (OpaquePointer) throws -> R
    ) throws -> R {
        let client = try currentClient()
        if sends { try Task.checkCancellation() }
        mongoc_client_set_sockettimeoutms(client, options.socketTimeoutMS)
        defer { mongoc_client_set_sockettimeoutms(client, socketTimeoutMS) }
        return try body(client)
    }

    /// Runs a command on `database` against the primary (or the only server) and returns the reply.
    /// `maxTimeMS` and `comment` are added unless the command sets them.
    public func runCommand(
        _ command: BSONDocument, database: String, options: OperationOptions = OperationOptions()
    ) throws -> BSONDocument {
        try MongoError.checkName(database, .database)
        return try withTimeout(options) { client in
            let reply = ReplyStorage()
            var error = bson_error_t()
            let command = try merged(command, with: options)
            let ok = command.withBSON { command in
                mongoc_client_command_simple(client, database, command, nil, reply.pointer, &error)
            }
            guard ok else { throw MongoError(error, reply: reply.document) }
            return reply.document ?? BSONDocument()
        }
    }

    /// `find` returning at most `limit` documents (0 = no limit) from the first cursor batches, stopping once they
    /// reach `maxBytes` BSON bytes (0 = no budget; the document that reaches it is kept).
    ///
    /// Stops early (and kills the cursor) when the calling task is cancelled.
    public func find(
        database: String, collection: String, filter: BSONDocument, options findOptions: BSONDocument,
        limit: Int, maxBytes: Int = 0, operation: OperationOptions = OperationOptions()
    ) throws -> [BSONDocument] {
        try Self.checkNames(database: database, collection: collection)
        return try withTimeout(operation) { client in
            guard let coll = mongoc_client_get_collection(client, database, collection) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid namespace \(database).\(collection)")
            }
            defer { mongoc_collection_destroy(coll) }
            let opts = try merged(findOptions, with: operation)
            let cursor = filter.withBSON { filter in
                opts.withBSON { opts in mongoc_collection_find_with_opts(coll, filter, opts, nil) }
            }
            guard let cursor else { throw MongoError(domain: .client, code: 0, message: "find returned no cursor") }
            return try drain(cursor, limit: limit, maxBytes: maxBytes)
        }
    }

    /// Runs a write command (`insert`, `update`, `delete`) with the connection's write concern (the URI's `w` and
    /// `wtimeoutMS`), which `runCommand` doesn't apply, and returns the reply. Write-concern errors throw.
    ///
    /// The reply is how Bison knows what happened (matched counts behind the editor's conflict check, write errors),
    /// so a connection's unacknowledged `w=0` becomes `w: 1` for these writes. Index changes (`createIndexes`,
    /// `dropIndexes`, `collMod`) are writes too.
    public func runWriteCommand(
        _ command: BSONDocument, database: String, options: OperationOptions = OperationOptions()
    ) throws -> BSONDocument {
        try MongoError.checkName(database, .database)
        return try withTimeout(options) { client in
            let reply = ReplyStorage()
            var error = bson_error_t()
            let command = try merged(command, with: options)
            let opts = Self.acknowledgedWriteOptions(client)
            let ok = command.withBSON { command in
                opts.withBSON { opts in
                    mongoc_client_write_command_with_opts(client, database, command, opts, reply.pointer, &error)
                }
            }
            guard ok else { throw MongoError(error, reply: reply.document) }
            return reply.document ?? BSONDocument()
        }
    }

    /// `aggregate` on a collection (or on the database when `collection` is nil, e.g. `$currentOp`), returning at
    /// most `limit` documents (0 = all). Stops early (and kills the cursor) when the calling task is cancelled.
    ///
    /// A pipeline that ends in `$out` or `$merge` writes: it's sent with an acknowledged write concern, and a
    /// write-concern error in the reply throws (see `writingAggregateCursor`).
    public func aggregate(
        database: String, collection: String?, pipeline: BSONDocument, options aggregateOptions: BSONDocument = [:],
        limit: Int = 0, maxBytes: Int = 0, operation: OperationOptions = OperationOptions()
    ) throws -> [BSONDocument] {
        try Self.checkNames(database: database, collection: collection)
        return try withTimeout(operation) { client in
            let cursor = try aggregateCursor(
                client, database: database, collection: collection, pipeline: pipeline,
                options: merged(aggregateOptions, with: operation))
            // A pipeline that writes has run by now and its reply is here: reading it sends nothing, and a cancel
            // arriving now must not report the finished write as never sent.
            return try drain(
                cursor, limit: limit, maxBytes: maxBytes, checksCancellation: !Self.endsWithWriteStage(pipeline))
        }
    }

    /// Whether `pipeline` (an array of stages) ends in `$out` or `$merge`, the only place a write stage can be. Decided
    /// as libmongoc decides it.
    public static func endsWithWriteStage(_ pipeline: BSONDocument) -> Bool {
        guard case .document(let last)? = pipeline.values.last else { return false }
        return last["$out"] != nil || last["$merge"] != nil
    }

    /// Runs a command that returns a cursor (e.g. `listIndexes`) and returns every document from it.
    public func runCursorCommand(
        _ command: BSONDocument, database: String, operation: OperationOptions = OperationOptions()
    ) throws -> [BSONDocument] {
        try MongoError.checkName(database, .database)
        return try withTimeout(operation) { client in
            // Caller-owned storage: a `bson_new()` reply leaks its heap struct, since libmongoc `bson_init`s it.
            let reply = ReplyStorage()
            var error = bson_error_t()
            let ok = try merged(command, with: operation).withBSON { command in
                mongoc_client_command_simple(client, database, command, nil, reply.pointer, &error)
            }
            guard ok else { throw MongoError(error, reply: reply.document) }
            guard let cursor = mongoc_cursor_new_from_command_reply_with_opts(client, reply.handOff(), nil) else {
                throw MongoError(domain: .client, code: 0, message: "The command returned no cursor")
            }
            return try drain(cursor, limit: 0)
        }
    }

    // MARK: Streaming cursors (exports, "load more")

    /// An open cursor and the limits of the operation that opened it, which each later read keeps.
    private struct OpenCursor {
        let pointer: OpaquePointer
        let operation: OperationOptions
        /// Opened by a pipeline that wrote (`$out`/`$merge`): its reply is already here, and reading it sends nothing.
        var wrote = false
    }

    private var cursors: [CursorToken: OpenCursor] = [:]
    private var nextCursorID = 0

    /// Opens a find cursor that stays on this worker; read it with `nextBatch` and always `closeCursor` it. The
    /// server sees the find with the first `nextBatch`.
    public func openFindCursor(
        database: String, collection: String, filter: BSONDocument, options findOptions: BSONDocument = [:],
        operation: OperationOptions = OperationOptions(maxTimeMS: 0)
    ) throws -> CursorToken {
        try Self.checkNames(database: database, collection: collection)
        let cursor = try withTimeout(operation) { client in
            guard let coll = mongoc_client_get_collection(client, database, collection) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid namespace \(database).\(collection)")
            }
            defer { mongoc_collection_destroy(coll) }
            let opts = try merged(findOptions, with: operation)
            let cursor = filter.withBSON { filter in
                opts.withBSON { opts in mongoc_collection_find_with_opts(coll, filter, opts, nil) }
            }
            guard let cursor else { throw MongoError(domain: .client, code: 0, message: "find returned no cursor") }
            return cursor
        }
        return register(cursor, operation: operation)
    }

    /// Opens an aggregate cursor that stays on this worker. A pipeline ending in `$out` or `$merge` runs (and writes)
    /// here, acknowledged; any other is sent with the first `nextBatch`.
    public func openAggregateCursor(
        database: String, collection: String?, pipeline: BSONDocument, options aggregateOptions: BSONDocument = [:],
        operation: OperationOptions = OperationOptions(maxTimeMS: 0)
    ) throws -> CursorToken {
        try Self.checkNames(database: database, collection: collection)
        let cursor = try withTimeout(operation) { client in
            try aggregateCursor(
                client, database: database, collection: collection, pipeline: pipeline,
                options: merged(aggregateOptions, with: operation))
        }
        return register(cursor, operation: operation, wrote: Self.endsWithWriteStage(pipeline))
    }

    /// Up to `max` (at least one) more documents, stopping once they reach `maxBytes` BSON bytes (0 or less = no
    /// budget; the document that reaches it is kept). The rest stay in the cursor for the next call. `isExhausted`
    /// once the server has no more. Reads with the socket timeout of the operation that opened the cursor, and sends
    /// nothing more (no `getMore`) once the calling task is cancelled.
    public func nextBatch(
        _ token: CursorToken, max: Int, maxBytes: Int = 0
    ) throws -> (documents: [BSONDocument], isExhausted: Bool) {
        guard let cursor = cursors[token] else { throw CancellationError() }
        return try withTimeout(cursor.operation, sends: !cursor.wrote) { _ in
            let batch = try read(
                cursor.pointer, limit: Swift.max(max, 1), maxBytes: maxBytes, checksCancellation: !cursor.wrote)
            return (batch.documents, batch.isExhausted || !mongoc_cursor_more(cursor.pointer))
        }
    }

    /// Destroys the cursor (killing it on the server if it's still open). Unknown tokens are ignored.
    public func closeCursor(_ token: CursorToken) {
        if let cursor = cursors.removeValue(forKey: token) { mongoc_cursor_destroy(cursor.pointer) }
    }

    public var openCursorCount: Int { cursors.count }

    private func register(_ cursor: OpaquePointer, operation: OperationOptions, wrote: Bool = false) -> CursorToken {
        nextCursorID += 1
        let token = CursorToken(id: nextCursorID)
        cursors[token] = OpenCursor(pointer: cursor, operation: operation, wrote: wrote)
        return token
    }

    /// The write concern Bison's own writes use: the connection's, unless it's unacknowledged (`w=0`), then `w: 1`.
    /// Only an acknowledged reply says what happened.
    private static func acknowledgedWriteOptions(_ client: OpaquePointer) -> BSONDocument {
        mongoc_write_concern_is_acknowledged(mongoc_client_get_write_concern(client)) ? [:] : ["writeConcern": ["w": 1]]
    }

    private func aggregateCursor(
        _ client: OpaquePointer, database: String, collection: String?, pipeline: BSONDocument, options: BSONDocument
    ) throws -> OpaquePointer {
        if Self.endsWithWriteStage(pipeline) {
            return try writingAggregateCursor(
                client, database: database, collection: collection, pipeline: pipeline, options: options)
        }
        let cursor: OpaquePointer?
        if let collection {
            guard let coll = mongoc_client_get_collection(client, database, collection) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid namespace \(database).\(collection)")
            }
            defer { mongoc_collection_destroy(coll) }
            cursor = pipeline.withBSON { pipeline in
                options.withBSON { opts in
                    mongoc_collection_aggregate(coll, MONGOC_QUERY_NONE, pipeline, opts, nil)
                }
            }
        } else {
            guard let db = mongoc_client_get_database(client, database) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid database name \(database)")
            }
            defer { mongoc_database_destroy(db) }
            cursor = pipeline.withBSON { pipeline in
                options.withBSON { opts in mongoc_database_aggregate(db, pipeline, opts, nil) }
            }
        }
        guard let cursor else { throw MongoError(domain: .client, code: 0, message: "aggregate returned no cursor") }
        return cursor
    }

    /// Runs an aggregate that writes (`$out`/`$merge`) as a read-write command, then reads its reply as a cursor.
    ///
    /// libmongoc's aggregate helper gives such a pipeline the connection's write concern, so on a `w=0` connection
    /// it's sent unacknowledged and a `$merge` that fails is reported as done; given a write concern in its options
    /// instead, it never looks at the reply's `writeConcernError`. The read-write command path applies an
    /// acknowledged write concern (as `runWriteCommand` does) and fails on a `writeConcernError`.
    private func writingAggregateCursor(
        _ client: OpaquePointer, database: String, collection: String?, pipeline: BSONDocument, options: BSONDocument
    ) throws -> OpaquePointer {
        var fields: [(String, BSONValue)] = [
            ("aggregate", collection.map { .string($0) } ?? .int32(1)), ("pipeline", .array(pipeline)),
        ]
        var cursorOptions: [(String, BSONValue)] = []
        var opts = Self.acknowledgedWriteOptions(client).map { ($0.key, $0.value) }
        for element in options {
            switch element.key {
            case "batchSize": cursorOptions.append((element.key, element.value))
            // libmongoc adds the connection's read concern unless the options carry one.
            case "readConcern": opts.append((element.key, element.value))
            default: fields.append((element.key, element.value))
            }
        }
        fields.append(("cursor", .document(try BSONDocument(cursorOptions))))
        let command = try BSONDocument(fields)
        let reply = ReplyStorage()
        var error = bson_error_t()
        let ok = try BSONDocument(opts).withBSON { opts in
            command.withBSON { command in
                mongoc_client_read_write_command_with_opts(client, database, command, nil, opts, reply.pointer, &error)
            }
        }
        guard ok else { throw MongoError(error, reply: reply.document) }
        guard let cursor = mongoc_cursor_new_from_command_reply_with_opts(client, reply.handOff(), nil) else {
            throw MongoError(domain: .client, code: 0, message: "aggregate returned no cursor")
        }
        return cursor
    }

    /// `listCollections` for `database`: one info document per collection/view.
    public func listCollections(
        database: String, options: OperationOptions = OperationOptions()
    ) throws -> [BSONDocument] {
        try MongoError.checkName(database, .database)
        return try withTimeout(options) { client in
            guard let db = mongoc_client_get_database(client, database) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid database name \(database)")
            }
            defer { mongoc_database_destroy(db) }
            let opts = try merged(BSONDocument(), with: options, includeComment: false)
            let cursor = opts.withBSON { mongoc_database_find_collections_with_opts(db, $0) }
            guard let cursor else {
                throw MongoError(domain: .client, code: 0, message: "listCollections returned no cursor")
            }
            return try drain(cursor, limit: 0)
        }
    }

    /// Metadata-based count (`count` command without a filter); never scans. Tagged with its comment like every
    /// other request (`count` takes one from MongoDB 4.4, the oldest Bison supports).
    public func estimatedDocumentCount(
        database: String, collection: String, options: OperationOptions = OperationOptions()
    ) throws -> Int64 {
        try Self.checkNames(database: database, collection: collection)
        return try withTimeout(options) { client in
            guard let coll = mongoc_client_get_collection(client, database, collection) else {
                throw MongoError(domain: .client, code: 0, message: "Invalid namespace \(database).\(collection)")
            }
            defer { mongoc_collection_destroy(coll) }
            let opts = try merged(BSONDocument(), with: options, includeComment: true)
            let reply = ReplyStorage()
            var error = bson_error_t()
            let count = opts.withBSON { opts in
                mongoc_collection_estimated_document_count(coll, opts, nil, reply.pointer, &error)
            }
            guard count >= 0 else { throw MongoError(error, reply: reply.document) }
            return count
        }
    }

    /// Returns the client to the pool (on this thread). Later calls fail with `CancellationError`; the thread
    /// itself ends when the worker is freed.
    func shutdown() {
        isShutDown = true
        for cursor in cursors.values { mongoc_cursor_destroy(cursor.pointer) }
        cursors = [:]
        if let client { pool.push(client) }
        client = nil
    }

    var restoredSocketTimeoutMS: Int32 { socketTimeoutMS }

    /// Destroys the pool on this thread (it joins libmongoc's monitor threads). Call after every worker's
    /// `shutdown()`.
    func destroyPool() {
        pool.destroy()
    }

    // MARK: One server at a time (cancel)

    /// How a command aimed at one server states its read preference.
    enum ServerReads {
        /// Lets a secondary answer too (the server id already picks the member).
        case anyMember
        /// As the client's own reads are routed: what a router fans `$currentOp` out to.
        case asClient
    }

    /// The servers libmongoc knows of, with their types ("RSPrimary", "RSSecondary", "Mongos", …).
    func knownServers() throws -> [(id: UInt32, type: String)] {
        let client = try currentClient()
        var count = 0
        guard let descriptions = mongoc_client_get_server_descriptions(client, &count) else { return [] }
        defer { mongoc_server_descriptions_destroy_all(descriptions, count) }
        return (0..<count).compactMap { index in
            guard let description = descriptions[index] else { return nil }
            let type = mongoc_server_description_type(description).map { String(cString: $0) } ?? "Unknown"
            return (mongoc_server_description_id(description), type)
        }
    }

    /// Runs `command` on the server with id `serverID`, whatever its role.
    func runCommand(
        _ command: BSONDocument, database: String, onServer serverID: UInt32, reads: ServerReads,
        options: OperationOptions
    ) throws -> BSONDocument {
        try MongoError.checkName(database, .database)
        return try withTimeout(options) { client in
            let reply = ReplyStorage()
            var error = bson_error_t()
            let anyMember = mongoc_read_prefs_new(MONGOC_READ_NEAREST)
            defer { mongoc_read_prefs_destroy(anyMember) }
            let prefs = reads == .anyMember ? anyMember : mongoc_client_get_read_prefs(client)
            let command = try merged(command, with: options)
            let ok = command.withBSON { command in
                mongoc_client_command_simple_with_server_id(
                    client, database, command, prefs, serverID, reply.pointer, &error)
            }
            guard ok else { throw MongoError(error, reply: reply.document) }
            return reply.document ?? BSONDocument()
        }
    }

    // MARK: Helpers

    /// Refuses names libmongoc would cut short at a NUL (see `MongoError.invalidName`), before anything is sent.
    static func checkNames(database: String, collection: String?) throws(MongoError) {
        try MongoError.checkName(database, .database)
        if let collection { try MongoError.checkName(collection, .collection) }
    }

    /// Adds `maxTimeMS` (and `comment`) unless the caller's options already set them.
    private func merged(
        _ base: BSONDocument, with options: OperationOptions, includeComment: Bool = true
    ) throws -> BSONDocument {
        var elements = base.map { ($0.key, $0.value) }
        if options.maxTimeMS > 0, base["maxTimeMS"] == nil { elements.append(("maxTimeMS", .int32(options.maxTimeMS))) }
        if includeComment, base["comment"] == nil { elements.append(("comment", .string(options.comment))) }
        return try BSONDocument(elements)
    }

    /// Copies every document out of `cursor`, then destroys it (which kills a still-open server cursor).
    /// Reads a cursor to the end, or until `limit` documents (0 = no limit) or `maxBytes` BSON bytes (0 or less = no
    /// budget; the document that reaches it is kept). Stops early when the calling task is cancelled.
    private func drain(_ cursor: OpaquePointer, limit: Int, maxBytes: Int = 0, checksCancellation: Bool = true) throws
        -> [BSONDocument]
    {
        defer { mongoc_cursor_destroy(cursor) }
        return try read(cursor, limit: limit, maxBytes: maxBytes, checksCancellation: checksCancellation).documents
    }

    /// Copies documents out of `cursor` until it has no more (`isExhausted`), `limit` documents (0 = no limit) or
    /// `maxBytes` BSON bytes (0 or less = no budget). The document that reaches the budget is kept, so a read always
    /// makes progress, and what's left stays in the cursor. A cursor that failed throws.
    ///
    /// Throws `CancellationError` once the calling task is cancelled, before the next document: fetching it may send
    /// the cursor's first command or a `getMore`.
    /// `checksCancellation: false` reads a reply that's already here (a `$out`/`$merge` cursor), which sends nothing.
    private func read(
        _ cursor: OpaquePointer, limit: Int, maxBytes: Int, checksCancellation: Bool = true
    ) throws -> (documents: [BSONDocument], isExhausted: Bool) {
        var documents: [BSONDocument] = []
        var bytes = 0
        var next: UnsafePointer<bson_t>?
        while limit == 0 || documents.count < limit, maxBytes <= 0 || bytes < maxBytes {
            if checksCancellation { try Task.checkCancellation() }
            guard mongoc_cursor_next(cursor, &next), let document = next else {
                try throwIfCursorFailed(cursor)
                return (documents, true)
            }
            let copy = try BSONDocument(copying: document)
            bytes += copy.byteCount
            documents.append(copy)
        }
        return (documents, false)
    }

    private func throwIfCursorFailed(_ cursor: OpaquePointer) throws {
        var error = bson_error_t()
        var reply: UnsafePointer<bson_t>?
        if mongoc_cursor_error_document(cursor, &error, &reply) {
            throw MongoError(error, reply: reply.flatMap { try? BSONDocument(copying: $0) })
        }
    }
}
