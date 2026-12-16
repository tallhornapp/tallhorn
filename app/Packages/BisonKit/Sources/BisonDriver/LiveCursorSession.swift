import BSONCore
import BisonDomain
import Foundation
import MongoCore

/// A script's cursors on one worker of their own (QRY-10): opened lazily, read batch by batch on demand, so an
/// open cursor holds a server cursor but no thread. Each call carries the time limit and a `tallhorn:script-…`
/// comment; cancelling the calling task kills the server operation through the pool's `cancellable`.
actor LiveCursorSession: CursorSession {
    private let pool: MongoPool
    private let host: String
    private let comment = OperationOptions.uniqueComment(prefix: "tallhorn:script")
    private var worker: MongoWorker?
    private var tokens: [Int: CursorToken] = [:]
    private var options: [Int: OperationOptions] = [:]
    private var nextID = 1
    private var isFinished = false

    init(pool: MongoPool, host: String) {
        self.pool = pool
        self.host = host
    }

    /// The session's worker, made on first use. Fails once the connection is closed (its pool then holds no clients),
    /// or while every worker the pool allows is reading.
    private func currentWorker() throws -> MongoWorker {
        guard !isFinished else { throw CancellationError() }
        if let worker { return worker }
        let made = try pool.makeWorker(name: "script-\(UUID().uuidString.prefix(8))")
        worker = made
        return made
    }

    /// A pipeline ending in `$out`/`$merge` runs (and writes) as its cursor opens: cancelled as a write, and one
    /// stopped after it was sent says that some documents may already have been written.
    func open(_ request: CursorRequest, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int {
        let worker = try await mapped { try currentWorker() }
        let operation = OperationOptions(maxTimeMS: maxTimeMS, comment: comment)
        var writes = false
        if case .aggregate(let pipeline, _, _) = request {
            writes = !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        }
        let token = try await mapped(writes: writes) {
            try await pool.cancellable(operation, writes: writes) {
                switch request {
                case .find(let query):
                    return try await worker.openFindCursor(
                        database: namespace.database, collection: namespace.collection, filter: query.filter,
                        options: try Self.findOptions(query), operation: operation)
                case .aggregate(let pipeline, let allowDiskUse, let collation):
                    var fields: [(String, BSONValue)] = []
                    if allowDiskUse { fields.append(("allowDiskUse", true)) }
                    if let collation { fields.append(("collation", .document(collation))) }
                    return try await worker.openAggregateCursor(
                        database: namespace.database, collection: namespace.collection,
                        pipeline: BSONDocument(array: pipeline.map { .document($0) }),
                        options: try BSONDocument(fields), operation: operation)
                }
            }
        }
        let id = nextID
        nextID += 1
        tokens[id] = token
        options[id] = operation
        return id
    }

    func next(_ cursor: Int, max: Int, maxBytes: Int?) async throws -> (documents: [BSONDocument], isExhausted: Bool) {
        guard let token = tokens[cursor], let operation = options[cursor], let worker else {
            throw CancellationError()
        }
        return try await mapped {
            try await pool.cancellable(operation) {
                try await worker.nextBatch(token, max: max, maxBytes: maxBytes ?? 0)
            }
        }
    }

    func close(_ cursor: Int) async {
        guard let token = tokens.removeValue(forKey: cursor), let worker else { return }
        options[cursor] = nil
        await worker.closeCursor(token)
    }

    func finish() async {
        guard !isFinished else { return }
        isFinished = true
        if let worker {
            for token in tokens.values { await worker.closeCursor(token) }
            await pool.retire(worker)
        }
        tokens = [:]
        options = [:]
        worker = nil
    }

    static func findOptions(_ query: FindQuery) throws -> BSONDocument {
        var fields: [(String, BSONValue)] = []
        if let projection = query.projection { fields.append(("projection", .document(projection))) }
        if let sort = query.sort { fields.append(("sort", .document(sort))) }
        if let collation = query.collation { fields.append(("collation", .document(collation))) }
        if query.skip > 0 { fields.append(("skip", .int64(Int64(query.skip)))) }
        if query.limit > 0 { fields.append(("limit", .int64(Int64(query.limit)))) }
        return try BSONDocument(fields)
    }

    private func mapped<R: Sendable>(writes: Bool = false, _ body: () async throws -> R) async throws -> R {
        do {
            return try await body()
        } catch let error where writes {
            throw LiveDatabaseClient.writeFailure(
                error, kind: WriteKind(operation: .aggregate, affectsMany: true), cancelled: Task.isCancelled,
                host: host)
        } catch {
            throw LiveDatabaseClient.problem(for: error, host: host)
        }
    }
}
