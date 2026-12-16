import BSONCore
import CMongo
import Foundation
import SuiteCore
import Synchronization

/// One open deployment: a libmongoc client pool plus the workers that use it (docs/ARCHITECTURE.md §4.3).
///
/// Create with `open(uri:configuration:)` and call `close()` when done; it returns every client to the pool before
/// destroying it. Both potentially block (DNS for `mongodb+srv`, joining monitor threads), so neither runs on the
/// caller's thread.
///
/// Every worker holds one client, so the pool is sized for the three fixed workers plus `maxExtraWorkers`, whatever
/// the URI's `maxPoolSize` says; a reader past that cap is refused rather than left waiting for a client.
public final class MongoPool: Sendable {
    /// Interactive work the user is waiting on, and writes. The first of `readers`.
    public let interactive: MongoWorker
    /// Workers for reads (finds, aggregations, commands), `interactive` first; each read goes to the least busy one.
    /// One worker is one thread and one connection, so independent reads (a dashboard's widgets, the overviews'
    /// statistics, two tabs) ran one after another: a dashboard's four widgets at a time took four round trips each.
    let readers: [MongoWorker]
    /// Reads under way on each of `readers`.
    private let readerLoad: Mutex<[Int]>
    /// Catalog work that shouldn't queue behind a slow query: listDatabases, listCollections, counts.
    public let metadata: MongoWorker
    /// Finds and kills server operations on cancel; never runs user work, so it's always free.
    let control: MongoWorker

    let handle: PoolHandle
    private let maxExtraWorkers: Int
    private let watcher: TopologyWatcher

    /// Whether any server can take reads, as libmongoc's background monitors see it: the current answer, then each
    /// change, until the pool closes. libmongoc reconnects on its own when a server comes back.
    public func reachability() -> AsyncStream<Bool> { watcher.updates() }

    private struct State {
        var isClosed = false
        /// Workers from `makeWorker` that aren't retired yet; `close()` shuts them down before destroying the pool.
        var extraWorkers: [ObjectIdentifier: MongoWorker] = [:]
    }
    private let state = Mutex(State())

    /// Read workers per pool: as many as a dashboard runs widgets at once.
    static let readerCount = 4

    /// The readers (interactive among them), metadata and control.
    static let fixedWorkers = readerCount + 2

    /// How libmongoc watches the deployment's servers (`serverMonitoringMode`).
    public enum ServerMonitoring: String, Sendable, Hashable {
        /// libmongoc's default: streaming on MongoDB 4.4+, so a failover shows at once. Closing the pool waits up to
        /// 500 ms for each streaming monitor to notice.
        case automatic = "auto"
        /// A `hello` every heartbeat; the pool closes at once. For short-lived pools such as Test Connection's.
        case polling = "poll"
    }

    public struct Configuration: Sendable, Hashable {
        public var appName: String
        /// PEM bundle used as `tlsCAFile` when TLS is on and the URI doesn't name its own.
        public var caFile: String?
        /// Applied only when the URI doesn't set `serverSelectionTimeoutMS` (libmongoc's default is 30 s).
        public var serverSelectionTimeoutMS: Int32
        /// Workers of their own (exports, script cursors) that can read at once, each holding a client.
        public var maxExtraWorkers: Int
        /// Applied only when the URI doesn't set `serverMonitoringMode`.
        public var serverMonitoring: ServerMonitoring

        public init(
            appName: String = "Tallhorn", caFile: String? = nil, serverSelectionTimeoutMS: Int32 = 10_000,
            maxExtraWorkers: Int = 5, serverMonitoring: ServerMonitoring = .automatic
        ) {
            self.appName = appName
            self.caFile = caFile
            self.serverSelectionTimeoutMS = serverSelectionTimeoutMS
            self.maxExtraWorkers = maxExtraWorkers
            self.serverMonitoring = serverMonitoring
        }
    }

    /// Whether `uri` connects with TLS (`tls=true`, `ssl=true`, or `mongodb+srv` by default), as libmongoc reads it;
    /// false when it doesn't parse. Only then does a connection need the exported trust bundle.
    public static func usesTLS(_ uriString: String) -> Bool {
        _ = MongoRuntime.initialize
        guard let uri = mongoc_uri_new_with_error(uriString, nil) else { return false }
        defer { mongoc_uri_destroy(uri) }
        return mongoc_uri_get_tls(uri)
    }

    /// What libmongoc reads for a string option of `uriString` once `configuration` applies (tests).
    static func configuredOption(_ name: String, of uriString: String, configuration: Configuration) -> String? {
        _ = MongoRuntime.initialize
        guard let uri = mongoc_uri_new_with_error(uriString, nil) else { return nil }
        defer { mongoc_uri_destroy(uri) }
        apply(configuration, to: uri)
        return mongoc_uri_get_option_as_utf8(uri, name, nil).map { String(cString: $0) }
    }

    /// The configuration's options, where the URI doesn't set its own.
    private static func apply(_ configuration: Configuration, to uri: OpaquePointer) {
        if mongoc_uri_get_option_as_int32(uri, MONGOC_URI_SERVERSELECTIONTIMEOUTMS, -1) == -1 {
            mongoc_uri_set_option_as_int32(
                uri, MONGOC_URI_SERVERSELECTIONTIMEOUTMS, configuration.serverSelectionTimeoutMS)
        }
        if configuration.serverMonitoring != .automatic,
            mongoc_uri_get_option_as_utf8(uri, MONGOC_URI_SERVERMONITORINGMODE, nil) == nil
        {
            mongoc_uri_set_option_as_utf8(
                uri, MONGOC_URI_SERVERMONITORINGMODE, configuration.serverMonitoring.rawValue)
        }
        if mongoc_uri_get_appname(uri) == nil { mongoc_uri_set_appname(uri, configuration.appName) }
        if let caFile = configuration.caFile, mongoc_uri_get_tls(uri),
            mongoc_uri_get_option_as_utf8(uri, MONGOC_URI_TLSCAFILE, nil) == nil
        {
            mongoc_uri_set_option_as_utf8(uri, MONGOC_URI_TLSCAFILE, caFile)
        }
    }

    /// Validates `uri` and prepares the pool on a dedicated thread. Servers aren't contacted until the first
    /// operation, but libmongoc resolves `mongodb+srv` hosts synchronously here.
    public static func open(uri: String, configuration: Configuration = Configuration()) async throws -> MongoPool {
        try await DedicatedThread.run(name: "app.tallhorn.mongo.open") {
            try MongoPool(uri: uri, configuration: configuration)
        }
    }

    /// Blocking: see `open(uri:configuration:)`.
    init(uri uriString: String, configuration: Configuration = Configuration()) throws(MongoError) {
        _ = MongoRuntime.initialize
        // A NUL would truncate the string at the C boundary (dropping `tls=true` and every later option), so the
        // connection could differ from the one shown; control characters have no business in a URI either.
        guard !uriString.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw MongoError(domain: .client, code: 0, message: "The connection string contains control characters.")
        }
        var error = bson_error_t()
        guard let uri = mongoc_uri_new_with_error(uriString, &error) else { throw MongoError(error) }
        defer { mongoc_uri_destroy(uri) }
        Self.apply(configuration, to: uri)
        // One client per worker, never more and never fewer: a URI's maxPoolSize=1 would leave the second worker
        // blocked forever in a pop.
        let maxExtraWorkers = max(configuration.maxExtraWorkers, 0)
        mongoc_uri_set_option_as_int32(
            uri, MONGOC_URI_MAXPOOLSIZE, Int32(clamping: Self.fixedWorkers + maxExtraWorkers))
        self.maxExtraWorkers = maxExtraWorkers

        // Workers restore this after each operation's own timeout.
        let socketTimeoutMS = mongoc_uri_get_option_as_int32(
            uri, MONGOC_URI_SOCKETTIMEOUTMS, cmongo_default_sockettimeoutms())
        guard let pool = mongoc_client_pool_new_with_error(uri, &error) else { throw MongoError(error) }
        // Must be configured before the first pop.
        mongoc_client_pool_set_error_api(pool, 2)
        let watcher = TopologyWatcher()
        self.watcher = watcher
        let handle = PoolHandle(pool, watcher: watcher.install(on: pool))
        self.handle = handle
        let readers = (0..<Self.readerCount).map { index in
            MongoWorker(
                name: index == 0 ? "interactive" : "reader-\(index)", pool: handle, socketTimeoutMS: socketTimeoutMS)
        }
        self.readers = readers
        interactive = readers[0]
        readerLoad = Mutex(Array(repeating: 0, count: Self.readerCount))
        metadata = MongoWorker(name: "metadata", pool: handle, socketTimeoutMS: socketTimeoutMS)
        control = MongoWorker(name: "control", pool: handle, socketTimeoutMS: socketTimeoutMS)
        self.socketTimeoutMS = socketTimeoutMS
    }

    private let socketTimeoutMS: Int32

    /// A worker of its own, for long-lived cursors (exports, scripts) that mustn't hold up interactive work.
    /// Shut it down with `retire(_:)`. Throws `CancellationError` once the pool is closed, and a `MongoError` when
    /// `maxExtraWorkers` are already reading.
    public func makeWorker(name: String) throws -> MongoWorker {
        try state.withLock { state throws -> MongoWorker in
            guard !state.isClosed else { throw CancellationError() }
            guard state.extraWorkers.count < maxExtraWorkers else {
                throw MongoError.workersExhausted(limit: maxExtraWorkers)
            }
            let worker = MongoWorker(name: name, pool: handle, socketTimeoutMS: socketTimeoutMS)
            state.extraWorkers[ObjectIdentifier(worker)] = worker
            return worker
        }
    }

    /// Returns a worker from `makeWorker` to the pool (closing its cursors).
    public func retire(_ worker: MongoWorker) async {
        await worker.shutdown()
        state.withLock { _ = $0.extraWorkers.removeValue(forKey: ObjectIdentifier(worker)) }
    }

    /// Shuts down every worker, including those from `makeWorker` that are still reading (an export, a script's
    /// cursors), so each returns its client, then destroys the pool. Safe to call more than once.
    public func close() async {
        let extraWorkers = state.withLock { state -> [MongoWorker]? in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            return Array(state.extraWorkers.values)
        }
        guard let extraWorkers else { return }
        // Before the monitors stop: as they do, they'd report every server gone.
        watcher.finish()
        handle.close()
        for worker in extraWorkers { await worker.shutdown() }
        for reader in readers { await reader.shutdown() }
        await metadata.shutdown()
        await control.shutdown()
        await control.destroyPool()
    }

    deinit {
        if !state.withLock({ $0.isClosed }) {
            MongoRuntime.logger.fault("MongoPool released without close(); its sockets and threads leak")
        }
    }

    /// `hello` against the deployment: proves reachability (and authentication, which runs on first use).
    public func hello(options: OperationOptions = OperationOptions()) async throws -> BSONDocument {
        try await Self.hello { command in try await metadata.runCommand(command, database: "admin", options: options) }
    }

    /// `hello`, or `isMaster` on MongoDB 4.4.0 and 4.4.1, which predate it and answer CommandNotFound.
    static func hello(_ run: (BSONDocument) async throws -> BSONDocument) async throws -> BSONDocument {
        do {
            return try await run(["hello": 1])
        } catch let error as MongoError
            where error.domain == .server && error.code == MongoError.ServerCode.commandNotFound
        {
            return try await run(["isMaster": 1])
        }
    }

    /// Database names and sizes. `authorizedDatabases` lets users without the cluster-wide `listDatabases`
    /// privilege see the databases they can use instead of failing.
    public func listDatabases(options: OperationOptions = OperationOptions()) async throws -> [BSONDocument] {
        let reply = try await metadata.runCommand(
            ["listDatabases": 1, "authorizedDatabases": true], database: "admin", options: options)
        guard case .array(let databases) = reply["databases"] else { return [] }
        return databases.values.compactMap { if case .document(let info) = $0 { info } else { nil } }
    }

    // MARK: Cancellation (docs/ARCHITECTURE.md §4.5, layers 1, 2 and 4)

    /// Runs `body` (one blocking operation tagged with `operation.comment`). If the calling task is cancelled
    /// meanwhile, the control worker kills the matching server operation so the blocked C call returns promptly,
    /// and the killed operation ends with `CancellationError`. An already-cancelled task starts nothing (nor does a
    /// worker send anything for one), and an operation that completes is never reported as cancelled: a write the
    /// server applied must be seen as applied.
    ///
    /// `writes`: the operation changes data. The kill is then retried until the operation has finished, however long
    /// it waits for its worker first (its own time limit bounds it once it runs), and an operation the server
    /// interrupted after the cancel throws the server's `MongoError` (its `interruption` set) instead of
    /// `CancellationError`: it had started, so part of it may have been applied. `CancellationError` then means
    /// nothing was sent.
    public func cancellable<R: Sendable>(
        _ operation: OperationOptions, writes: Bool = false, _ body: () async throws -> R
    ) async throws -> R {
        try Task.checkCancellation()
        let finished = Flag()
        do {
            return try await withTaskCancellationHandler {
                defer { finished.set() }
                return try await body()
            } onCancel: {
                Task { [control] in
                    await Self.kill(
                        comment: operation.comment, using: control, until: { finished.isSet },
                        attempts: writes ? nil : Self.readKillAttempts)
                }
            }
        } catch let error as MongoError where !writes && Task.isCancelled && error.isInterruption {
            throw CancellationError()
        }
    }

    /// How many times a cancelled read is looked for: a read that hasn't reached the server after this long sends
    /// nothing once its worker gets to it.
    static let readKillAttempts = 20

    /// Kills the server operations tagged `comment`. The operation may not have reached the server yet when a
    /// cancel arrives, so this retries until it's found or `until()` reports the operation finished: up to
    /// `attempts` times, or as long as that takes when `attempts` is nil.
    static func kill(
        comment: String, using control: MongoWorker, until finished: @Sendable () -> Bool, attempts: Int?,
        pause: @Sendable (Int) -> Duration = killPause(after:)
    ) async {
        var attempt = 0
        while attempts.map({ attempt < $0 }) ?? true {
            if finished() { return }
            if let killed = try? await control.killOperations(comment: comment), killed > 0 { return }
            try? await Task.sleep(for: pause(attempt))
            attempt += 1
        }
    }

    /// The wait before looking again: briefly at first (an operation usually reaches the server at once), then less
    /// and less often while it waits behind another one on its worker (which sends nothing once it's cancelled), so a
    /// write queued for long doesn't keep the control worker busy.
    static func killPause(after attempt: Int) -> Duration {
        switch attempt {
        case ..<readKillAttempts: .milliseconds(50)
        case ..<(readKillAttempts * 2): .milliseconds(500)
        default: .seconds(5)
        }
    }

    /// Runs `body` on the least busy reader, the first of the least busy when several are.
    private func onReader<R>(_ body: (MongoWorker) async throws -> R) async throws -> R {
        let index = readerLoad.withLock { load in
            let index = Self.leastBusy(load)
            load[index] += 1
            return index
        }
        defer { readerLoad.withLock { $0[index] -= 1 } }
        return try await body(readers[index])
    }

    /// The index of the smallest load; the first of them on a tie (`interactive` when every reader is idle).
    static func leastBusy(_ load: [Int]) -> Int {
        load.indices.min { load[$0] < load[$1] } ?? 0
    }

    /// `find` that honours task cancellation (see `cancellable`) and stops reading at `maxBytes` (0 = no budget).
    public func find(
        database: String, collection: String, filter: BSONDocument, options: BSONDocument = [:], limit: Int,
        maxBytes: Int = 0, operation: OperationOptions = OperationOptions()
    ) async throws -> [BSONDocument] {
        try await cancellable(operation) {
            try await onReader { reader in
                try await reader.find(
                    database: database, collection: collection, filter: filter, options: options, limit: limit,
                    maxBytes: maxBytes, operation: operation)
            }
        }
    }

    /// `aggregate` that honours task cancellation (see `cancellable`). A pipeline ending in `$out` or `$merge` is
    /// cancelled as a write (`cancellable(_:writes:_:)`), and sent with an acknowledged write concern.
    public func aggregate(
        database: String, collection: String?, pipeline: BSONDocument, options: BSONDocument = [:], limit: Int = 0,
        maxBytes: Int = 0, operation: OperationOptions = OperationOptions()
    ) async throws -> [BSONDocument] {
        try await cancellable(operation, writes: MongoWorker.endsWithWriteStage(pipeline)) {
            try await onReader { reader in
                try await reader.aggregate(
                    database: database, collection: collection, pipeline: pipeline, options: options, limit: limit,
                    maxBytes: maxBytes, operation: operation)
            }
        }
    }

    /// A read command on the least busy reader that honours task cancellation (see `cancellable`).
    public func command(
        _ command: BSONDocument, database: String, operation: OperationOptions = OperationOptions()
    ) async throws -> BSONDocument {
        try await cancellable(operation) {
            try await onReader { reader in try await reader.runCommand(command, database: database, options: operation)
            }
        }
    }

    /// A write command (`insert`, `update`, `delete`, an index change) with the connection's write concern (see
    /// `MongoWorker.runWriteCommand`), cancelled as a write: `CancellationError` means it wasn't sent, and an
    /// interruption after sending throws the server's error (see `cancellable(_:writes:_:)`).
    ///
    /// `ownWorker`: run it on a worker of its own when one is free, so a long write (an index build) doesn't hold up
    /// browsing; on the interactive worker otherwise.
    public func writeCommand(
        _ command: BSONDocument, database: String, operation: OperationOptions = OperationOptions(),
        ownWorker: Bool = false
    ) async throws -> BSONDocument {
        let own = ownWorker ? (try? makeWorker(name: "write-\(UUID().uuidString.prefix(8))")) : nil
        let worker = own ?? interactive
        do {
            let reply = try await cancellable(operation, writes: true) {
                try await worker.runWriteCommand(command, database: database, options: operation)
            }
            if let own { await retire(own) }
            return reply
        } catch {
            if let own { await retire(own) }
            throw error
        }
    }
}

/// What to stream: a find or an aggregation.
public enum StreamSource: Sendable {
    case find(filter: BSONDocument, options: BSONDocument)
    case aggregate(pipeline: BSONDocument, options: BSONDocument)
}

extension MongoPool {
    /// Reads every result in batches on a worker of its own (so a long export doesn't hold up browsing), calling
    /// `body` per batch. The cursor and worker are always released, including on error and cancellation. Returns
    /// the number of documents read.
    @discardableResult
    public func stream(
        database: String, collection: String, source: StreamSource, batchSize: Int = 1_000,
        operation: OperationOptions = OperationOptions(maxTimeMS: 0),
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        let worker = try makeWorker(name: "stream-\(UUID().uuidString.prefix(8))")
        var token: CursorToken?
        var total = 0
        do {
            // A pipeline ending in `$out`/`$merge` runs as its cursor opens.
            token =
                switch source {
                case .find(let filter, let options):
                    try await worker.openFindCursor(
                        database: database, collection: collection, filter: filter, options: options,
                        operation: operation)
                case .aggregate(let pipeline, let options):
                    try await cancellable(operation, writes: MongoWorker.endsWithWriteStage(pipeline)) {
                        try await worker.openAggregateCursor(
                            database: database, collection: collection, pipeline: pipeline, options: options,
                            operation: operation)
                    }
                }
            // The first batch of a pipeline that wrote is its reply, already here: a cancel now mustn't report the
            // finished write as never sent.
            var wrote =
                if case .aggregate(let pipeline, _) = source { MongoWorker.endsWithWriteStage(pipeline) } else { false }
            while let current = token {
                if !wrote { try Task.checkCancellation() }
                wrote = false
                let batch = try await cancellable(operation) { try await worker.nextBatch(current, max: batchSize) }
                total += batch.documents.count
                if !batch.documents.isEmpty { try await body(batch.documents) }
                if batch.isExhausted { break }
            }
        } catch {
            if let token { await worker.closeCursor(token) }
            await retire(worker)
            throw error
        }
        if let token { await worker.closeCursor(token) }
        await retire(worker)
        return total
    }
}

extension MongoWorker {
    /// Kills this user's in-progress operations whose `comment` matches, on the server that runs each one: a read
    /// with a secondary read preference runs on a secondary, and `killOp` sent elsewhere only answers ok. Returns
    /// how many kills the servers confirmed (the operation gone, or marked `killPending`).
    func killOperations(comment: String) throws -> Int {
        var confirmed = 0
        for server in try knownServers() where Self.runsOperations(serverType: server.type) {
            // A member that's down mustn't stop the kill on the one that runs the operation.
            confirmed += (try? killOperations(comment: comment, onServer: server)) ?? 0
        }
        return confirmed
    }

    private func killOperations(comment: String, onServer server: (id: UInt32, type: String)) throws -> Int {
        let control = OperationOptions(maxTimeMS: 5_000, comment: "tallhorn:control")
        // A router reports (and kills) operations on the shard members it routed them to.
        let reads: ServerReads = ["Mongos", "LoadBalancer"].contains(server.type) ? .asClient : .anyMember
        func operations() throws -> [BSONDocument] {
            try currentOperations(comment: comment, onServer: server.id, reads: reads, options: control)
        }
        let opids = try operations().compactMap { $0["opid"] }
        guard !opids.isEmpty else { return 0 }
        for opid in opids {
            _ = try runCommand(
                try BSONDocument([("killOp", .int32(1)), ("op", opid)]), database: "admin", onServer: server.id,
                reads: reads, options: control)
        }
        return Self.confirmedKills(of: opids, remaining: try operations())
    }

    /// This user's operations on one server whose command carries `comment`.
    private func currentOperations(
        comment: String, onServer serverID: UInt32, reads: ServerReads, options: OperationOptions
    ) throws -> [BSONDocument] {
        let command = try BSONDocument([
            ("aggregate", .int32(1)),
            (
                "pipeline",
                .array(
                    BSONDocument(array: [
                        .document(["$currentOp": .document(["allUsers": false, "idleConnections": false])]),
                        .document(["$match": .document(["command.comment": .string(comment)])]),
                    ]))
            ),
            ("cursor", .document([:])),
        ])
        let reply = try runCommand(command, database: "admin", onServer: serverID, reads: reads, options: options)
        guard case .document(let cursor)? = reply["cursor"], case .array(let batch)? = cursor["firstBatch"] else {
            return []
        }
        return batch.values.compactMap { if case .document(let operation) = $0 { operation } else { nil } }
    }

    /// Servers that can run a user's operation: not arbiters, ghosts or servers not yet reached. (RSOther covers
    /// hidden members, which run operations over a direct connection.)
    static func runsOperations(serverType: String) -> Bool {
        ["Standalone", "Mongos", "RSPrimary", "RSSecondary", "RSOther", "LoadBalancer"].contains(serverType)
    }

    /// How many of `opids` a later `$currentOp` shows gone or marked `killPending`; a plain ok from `killOp` proves
    /// nothing (it answers ok for an operation it doesn't have).
    static func confirmedKills(of opids: [BSONValue], remaining: [BSONDocument]) -> Int {
        opids.count { opid in
            guard let operation = remaining.first(where: { $0["opid"] == opid }) else { return true }
            return operation["killPending"] == .bool(true)
        }
    }
}

extension MongoError {
    /// The server interrupted the operation (killOp, or a cursor killed by us).
    var isInterruption: Bool {
        domain == .server && [11601, 11602, 237, 175].contains(code)
    }
}

/// A thread-safe one-way flag.
final class Flag: Sendable {
    private let value = Atomic(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}
