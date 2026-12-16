import BSONCore
import Foundation
import SuiteCore

/// Wraps a client so every write fails (CONN-17). Reads pass through. Used for connections marked read-only, as a
/// last line of defence behind `ConfirmationPolicy` (which already refuses writes there).
public struct ReadOnlyDatabaseClient: DatabaseClient {
    public let base: any DatabaseClient

    public init(_ base: any DatabaseClient) { self.base = base }

    public static let refusal = Problem(
        title: String(
            localized: "readOnlyDatabaseClient.thisConnectionIsRead", defaultValue: "This connection is read-only"),
        message: String(
            localized: "readOnlyDatabaseClient.bisonDoesntChangeData",
            defaultValue: "Tallhorn doesn't change data on read-only connections."),
        recoverySuggestion: String(
            localized: "readOnlyDatabaseClient.turnOffReadOnly",
            defaultValue: "Turn off “Read-only” in the connection's settings to edit data."))

    public func listDatabases() async throws -> [DatabaseInfo] { try await base.listDatabases() }
    public func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
        try await base.listCollections(in: database, maxTimeMS: maxTimeMS)
    }
    public func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
        try await base.find(query, in: namespace)
    }
    public func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
        try await base.estimatedCount(of: namespace, maxTimeMS: maxTimeMS)
    }
    public func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    {
        try await base.count(filter, in: namespace, collation: collation, maxTimeMS: maxTimeMS)
    }
    public func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
        try await base.sample(size, in: namespace)
    }
    public func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats {
        try await base.collectionStats(of: namespace, maxTimeMS: maxTimeMS)
    }
    public func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats {
        try await base.databaseStats(database, maxTimeMS: maxTimeMS)
    }
    public func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    { throw Self.refusal }
    public func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult { throw Self.refusal }
    public func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult { throw Self.refusal }
    public func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult { throw Self.refusal }
    public func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32)
        async throws -> Int64
    { throw Self.refusal }
    public func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions)
        async throws -> [BSONDocument]
    {
        guard SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty else {
            throw Self.refusal
        }
        return try await base.aggregate(pipeline, in: namespace, options: options)
    }
    public func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await base.listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }
    public func createIndex(
        keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> String { throw Self.refusal }
    public func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
        throw Self.refusal
    }
    public func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    { throw Self.refusal }
    /// `executionStats` runs the pipeline, so write stages are refused here too rather than trusting the server
    /// to reject them under explain.
    public func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    {
        if case .aggregate(let pipeline, _) = target,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw Self.refusal
        }
        return try await base.explain(target, in: namespace, maxTimeMS: maxTimeMS)
    }
    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        if case .aggregate(let pipeline, _) = target,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw Self.refusal
        }
        return try await base.stream(target, in: namespace, batchSize: batchSize, body)
    }

    public func cursorSession() -> any CursorSession { ReadOnlyCursorSession(base: base.cursorSession()) }

    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int, maxTimeMS: Int32?,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int {
        if case .aggregate(let pipeline, _) = target,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw Self.refusal
        }
        return try await base.stream(target, in: namespace, batchSize: batchSize, maxTimeMS: maxTimeMS, body)
    }
    public func close() async { await base.close() }
    public func serverReachability() -> AsyncStream<Bool> { base.serverReachability() }
    public func indexSpecs(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await base.indexSpecs(in: namespace, maxTimeMS: maxTimeMS)
    }
    public func shardedCollections(in database: String, maxTimeMS: Int32) async throws -> Set<String> {
        try await base.shardedCollections(in: database, maxTimeMS: maxTimeMS)
    }
}

/// Refuses pipelines that write (`$out`/`$merge`) on read-only connections; everything else passes through.
struct ReadOnlyCursorSession: CursorSession {
    let base: any CursorSession

    func open(_ request: CursorRequest, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int {
        if case .aggregate(let pipeline, _, _) = request,
            !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
        {
            throw ReadOnlyDatabaseClient.refusal
        }
        return try await base.open(request, in: namespace, maxTimeMS: maxTimeMS)
    }

    func next(_ cursor: Int, max: Int, maxBytes: Int?) async throws -> (documents: [BSONDocument], isExhausted: Bool) {
        try await base.next(cursor, max: max, maxBytes: maxBytes)
    }

    func close(_ cursor: Int) async { await base.close(cursor) }
    func finish() async { await base.finish() }
}
