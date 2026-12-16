import BSONCore
import BisonDomain
import Foundation
import SuiteCore
import Synchronization

/// Lists fixed collections and answers statistics from a script, counting how many requests run at once.
public final class ScriptedStatsClient: DatabaseClient {
    public let collections: Result<[CollectionInfo], any Error>
    public let script: @Sendable (String) async throws -> CollectionStats
    public let totals: @Sendable (String) async throws -> DatabaseStats
    public let databases: [DatabaseInfo]?
    /// What `indexSpecs` lists per collection, and `shardedCollections` per database (nil: a catalog it can't read,
    /// so the overview falls back on shard counts).
    public let indexes: @Sendable (String) async throws -> [IndexInfo]
    public let sharded: Result<Set<String>, any Error>?
    public let base: any DatabaseClient
    public let counters = Mutex((running: 0, peak: 0, calls: [String]()))

    public init(
        collections: Result<[CollectionInfo], any Error>,
        databases: [DatabaseInfo]? = nil,
        totals: @escaping @Sendable (String) async throws -> DatabaseStats = { _ in DatabaseStats() },
        indexes: @escaping @Sendable (String) async throws -> [IndexInfo] = { _ in [] },
        sharded: Result<Set<String>, any Error>? = nil,
        script: @escaping @Sendable (String) async throws -> CollectionStats
    ) async throws {
        self.collections = collections
        self.totals = totals
        self.indexes = indexes
        self.sharded = sharded
        self.databases = databases
        self.script = script
        base = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    }

    public var peak: Int { counters.withLock { $0.peak } }
    public var calls: [String] { counters.withLock { $0.calls } }
    /// `databaseStats` requests, counted apart from the collection ones.
    public let databaseCounters = Mutex((running: 0, peak: 0, calls: [String]()))
    public var databasePeak: Int { databaseCounters.withLock { $0.peak } }
    public var databaseCalls: [String] { databaseCounters.withLock { $0.calls } }

    public func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
        try collections.get()
    }

    public func collectionStats(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> CollectionStats {
        counters.withLock {
            $0.running += 1
            $0.peak = max($0.peak, $0.running)
            $0.calls.append(namespace.collection)
        }
        defer { counters.withLock { $0.running -= 1 } }
        await Task.yield()
        return try await script(namespace.collection)
    }

    public func databaseStats(_ database: String, maxTimeMS: Int32) async throws -> DatabaseStats {
        databaseCounters.withLock {
            $0.running += 1
            $0.peak = max($0.peak, $0.running)
            $0.calls.append(database)
        }
        defer { databaseCounters.withLock { $0.running -= 1 } }
        await Task.yield()
        return try await totals(database)
    }

    public func listDatabases() async throws -> [DatabaseInfo] {
        if let databases { return databases }
        _ = try collections.get()
        return try await base.listDatabases()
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
    public func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    { try await base.insert(documents, into: namespace, maxTimeMS: maxTimeMS) }
    public func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.update(filter, with: update, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    public func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
    }
    public func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.update(filter, pipeline: pipeline, in: namespace, maxTimeMS: maxTimeMS)
    }
    public func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32)
        async throws -> Int64
    { try await base.delete(filter, in: namespace, multi: multi, maxTimeMS: maxTimeMS) }
    public func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions)
        async throws
        -> [BSONDocument]
    { try await base.aggregate(pipeline, in: namespace, options: options) }
    public func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await base.listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }
    public func createIndex(
        keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> String {
        try await base.createIndex(keys: keys, options: options, in: namespace, maxTimeMS: maxTimeMS)
    }
    public func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
        try await base.dropIndex(named: name, in: namespace, maxTimeMS: maxTimeMS)
    }
    public func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    { try await base.setIndexHidden(hidden, named: name, in: namespace, maxTimeMS: maxTimeMS) }
    public func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    { try await base.explain(target, in: namespace, maxTimeMS: maxTimeMS) }
    public func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int { try await base.stream(target, in: namespace, batchSize: batchSize, body) }
    public func indexSpecs(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await indexes(namespace.collection)
    }
    public func shardedCollections(in database: String, maxTimeMS: Int32) async throws -> Set<String> {
        guard let sharded else { throw CancellationError() }
        return try sharded.get()
    }
    public func close() async {}
}
