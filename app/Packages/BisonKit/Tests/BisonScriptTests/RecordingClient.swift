import BSONCore
import BisonDomain
import Foundation
import Synchronization

/// A `DatabaseClient` that forwards to another and records what reached it: counts with their collation, writes (with
/// their filters), the time limit of every call, and every cursor the run's session opened, read and closed (with how
/// many were open at the time).
final class RecordingClient: DatabaseClient {
    struct Calls: Sendable {
        var counts: [(filter: BSONDocument, collation: BSONDocument?, maxTimeMS: Int32)] = []
        /// Every write and index change, by name.
        var writes: [String] = []
        /// The filter of each update, replacement and delete, as sent.
        var writeFilters: [BSONDocument] = []
        var aggregates: [[BSONDocument]] = []
        var explains: [ExplainTarget] = []
        /// Each call that carries a time limit, by name, with the limit it got.
        var timeLimits: [(call: String, maxTimeMS: Int32)] = []
        var opened: [CursorRequest] = []
        /// How many session cursors were still open when each one opened.
        var openAtOpen: [Int] = []
        var open: Set<Int> = []
        var closed = 0
        /// Each batch read from a session cursor: how many documents and bytes it asked for at most, and how many
        /// documents came back.
        var batches: [(max: Int, maxBytes: Int?, count: Int)] = []
        /// How many times a run's cursor session was finished (a cancel finishes it, and so does the run's end).
        var finished = 0
    }

    let base: any DatabaseClient
    let calls = Mutex(Calls())
    /// Runs before each insert reaches `base`: a test makes it throw (a server's error) or wait.
    let beforeInsert: @Sendable ([BSONDocument]) async throws -> Void

    init(_ base: any DatabaseClient) {
        self.base = base
        beforeInsert = { _ in }
    }

    init(_ base: any DatabaseClient, beforeInsert: @escaping @Sendable ([BSONDocument]) async throws -> Void) {
        self.base = base
        self.beforeInsert = beforeInsert
    }

    private func record(_ call: String, _ maxTimeMS: Int32) {
        calls.withLock { $0.timeLimits.append((call, maxTimeMS)) }
    }

    func cursorSession() -> any CursorSession {
        RecordingSession(base: BufferedCursorSession(client: base), owner: self)
    }

    func listDatabases() async throws -> [DatabaseInfo] { try await base.listDatabases() }
    func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
        record("listCollections", maxTimeMS)
        return try await base.listCollections(in: database, maxTimeMS: maxTimeMS)
    }
    func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
        try await base.find(query, in: namespace)
    }
    func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
        record("estimatedCount", maxTimeMS)
        return try await base.estimatedCount(of: namespace, maxTimeMS: maxTimeMS)
    }
    func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    {
        calls.withLock { $0.counts.append((filter, collation, maxTimeMS)) }
        record("count", maxTimeMS)
        return try await base.count(filter, in: namespace, collation: collation, maxTimeMS: maxTimeMS)
    }
    func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
        try await base.sample(size, in: namespace)
    }
    func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    {
        calls.withLock { $0.writes.append("insert") }
        record("insert", maxTimeMS)
        try await beforeInsert(documents)
        return try await base.insert(documents, into: namespace, maxTimeMS: maxTimeMS)
    }
    func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult {
        calls.withLock {
            $0.writes.append("update")
            $0.writeFilters.append(filter)
        }
        record("update", maxTimeMS)
        return try await base.update(filter, with: update, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        calls.withLock {
            $0.writes.append("replace")
            $0.writeFilters.append(filter)
        }
        record("replace", maxTimeMS)
        return try await base.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
    }
    func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        calls.withLock { $0.writes.append("updatePipeline") }
        record("updatePipeline", maxTimeMS)
        return try await base.update(filter, pipeline: pipeline, in: namespace, maxTimeMS: maxTimeMS)
    }
    func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
        -> Int64
    {
        calls.withLock {
            $0.writes.append("delete")
            $0.writeFilters.append(filter)
        }
        record("delete", maxTimeMS)
        return try await base.delete(filter, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions) async throws
        -> [BSONDocument]
    {
        calls.withLock { $0.aggregates.append(pipeline) }
        record("aggregate", options.maxTimeMS)
        return try await base.aggregate(pipeline, in: namespace, options: options)
    }
    func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        record("listIndexes", maxTimeMS)
        return try await base.listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }
    func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws -> String
    {
        calls.withLock { $0.writes.append("createIndex") }
        record("createIndex", maxTimeMS)
        return try await base.createIndex(keys: keys, options: options, in: namespace, maxTimeMS: maxTimeMS)
    }
    func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
        calls.withLock { $0.writes.append("dropIndex") }
        record("dropIndex", maxTimeMS)
        try await base.dropIndex(named: name, in: namespace, maxTimeMS: maxTimeMS)
    }
    func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    {
        record("setIndexHidden", maxTimeMS)
        try await base.setIndexHidden(hidden, named: name, in: namespace, maxTimeMS: maxTimeMS)
    }
    func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    {
        calls.withLock { $0.explains.append(target) }
        record("explain", maxTimeMS)
        return try await base.explain(target, in: namespace, maxTimeMS: maxTimeMS)
    }
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int { try await base.stream(target, in: namespace, batchSize: batchSize, body) }
    func close() async { await base.close() }
}

/// The run's cursor session, recording opens, batches and closes for `RecordingClient`.
private actor RecordingSession: CursorSession {
    let base: BufferedCursorSession
    let owner: RecordingClient

    init(base: BufferedCursorSession, owner: RecordingClient) {
        self.base = base
        self.owner = owner
    }

    func open(_ request: CursorRequest, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int {
        // The in-memory client can't apply a pipeline's collation (its session refuses one): tests check the
        // collation reached the session, and read the sample data without it.
        var read = request
        if case .aggregate(let pipeline, let allowDiskUse, _) = request {
            read = .aggregate(pipeline, allowDiskUse: allowDiskUse)
        }
        let id = try await base.open(read, in: namespace, maxTimeMS: maxTimeMS)
        owner.calls.withLock { calls in
            calls.opened.append(request)
            calls.openAtOpen.append(calls.open.count)
            calls.open.insert(id)
            calls.timeLimits.append(("openCursor", maxTimeMS))
        }
        return id
    }

    func next(_ cursor: Int, max: Int, maxBytes: Int?) async throws -> (documents: [BSONDocument], isExhausted: Bool) {
        let batch = try await base.next(cursor, max: max, maxBytes: maxBytes)
        owner.calls.withLock { $0.batches.append((max, maxBytes, batch.documents.count)) }
        return batch
    }

    func close(_ cursor: Int) async {
        owner.calls.withLock { calls in
            if calls.open.remove(cursor) != nil { calls.closed += 1 }
        }
        await base.close(cursor)
    }

    func finish() async {
        owner.calls.withLock { $0.finished += 1 }
        await base.finish()
    }
}

/// A write that waits until the test lets it go, whatever cancellation says: like a write already on the server, it
/// is applied even after the run that sent it was cancelled.
final class HeldWrite: Sendable {
    private let entered = Mutex(0)
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    /// How many writes have reached the hold.
    var count: Int { entered.withLock { $0 } }

    func hold() async {
        entered.withLock { $0 += 1 }
        // A task of its own, which the run's cancellation doesn't reach.
        let stream = stream
        await Task { for await _ in stream { break } }.value
    }

    func release() { continuation.finish() }
}
