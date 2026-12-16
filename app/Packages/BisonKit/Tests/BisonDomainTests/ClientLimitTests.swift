import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

private let users = MongoNamespace(database: "qa_shop", collection: "users")

/// Forwards to an in-memory client and records each call's time limit by name.
private final class LimitRecorder: DatabaseClient {
    let base: any DatabaseClient
    let limits = Mutex<[(call: String, maxTimeMS: Int32)]>([])

    init(_ base: any DatabaseClient) { self.base = base }

    var recorded: [(call: String, maxTimeMS: Int32)] { limits.withLock { $0 } }

    private func record(_ call: String, _ maxTimeMS: Int32) { limits.withLock { $0.append((call, maxTimeMS)) } }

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
    { try await base.count(filter, in: namespace, collation: collation, maxTimeMS: maxTimeMS) }
    func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
        try await base.sample(size, in: namespace)
    }
    func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    {
        record("insert", maxTimeMS)
        return try await base.insert(documents, into: namespace, maxTimeMS: maxTimeMS)
    }
    func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult {
        record("update", maxTimeMS)
        return try await base.update(filter, with: update, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        record("replace", maxTimeMS)
        return try await base.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
    }
    func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        record("updatePipeline", maxTimeMS)
        return try await base.update(filter, pipeline: pipeline, in: namespace, maxTimeMS: maxTimeMS)
    }
    func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
        -> Int64
    {
        record("delete", maxTimeMS)
        return try await base.delete(filter, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions) async throws
        -> [BSONDocument]
    { try await base.aggregate(pipeline, in: namespace, options: options) }
    func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        record("listIndexes", maxTimeMS)
        return try await base.listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }
    func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws -> String
    {
        record("createIndex", maxTimeMS)
        return try await base.createIndex(keys: keys, options: options, in: namespace, maxTimeMS: maxTimeMS)
    }
    func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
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
        record("explain", maxTimeMS)
        return try await base.explain(target, in: namespace, maxTimeMS: maxTimeMS)
    }
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int { try await base.stream(target, in: namespace, batchSize: batchSize, body) }
    func close() async {}
}

private func recorder() async throws -> LimitRecorder {
    LimitRecorder(try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h")))
}

@Test("calls that don't name a time limit get the default one", .spec("QRY-10"))
func callsWithoutALimitGetTheDefault() async throws {
    let client = try await recorder()
    let items = MongoNamespace(database: "qa_shop", collection: "items")
    _ = try await client.listCollections(in: "qa_shop")
    _ = try await client.estimatedCount(of: users)
    _ = try await client.listIndexes(in: users)
    _ = try await client.explain(.find(FindQuery()), in: users)
    _ = try await client.insert([["_id": 1]], into: items)
    _ = try await client.update(["_id": 1], with: ["$set": ["a": 1]], in: items, multi: false)
    _ = try await client.replace(["_id": 1], with: ["a": 2], in: items)
    _ = try await client.delete(["_id": 1], in: items, multi: false)
    let name = try await client.createIndex(keys: ["a": 1], options: [:], in: items)
    try await client.setIndexHidden(true, named: name, in: items)
    try await client.dropIndex(named: name, in: items)
    #expect(client.recorded.count == 11)
    #expect(client.recorded.allSatisfy { $0.maxTimeMS == FindQuery.defaultMaxTimeMS })
}

@Test("a read-only connection passes each read's time limit on", .spec("CONN-17"))
func readOnlyPassesTimeLimitsOn() async throws {
    let base = try await recorder()
    let client = ReadOnlyDatabaseClient(base)
    _ = try await client.listCollections(in: "qa_shop", maxTimeMS: 1)
    _ = try await client.estimatedCount(of: users, maxTimeMS: 2)
    _ = try await client.listIndexes(in: users, maxTimeMS: 3)
    _ = try await client.explain(.find(FindQuery()), in: users, maxTimeMS: 4)
    #expect(base.recorded.map(\.call) == ["listCollections", "estimatedCount", "listIndexes", "explain"])
    #expect(base.recorded.map(\.maxTimeMS) == [1, 2, 3, 4])
}

@Test("a buffered cursor's batch stops at its byte budget and the next one carries on", .spec("QRY-10"))
func bufferedSessionByteBudget() async throws {
    let documents: [BSONDocument] = (0..<5).map {
        ["_id": .int32(Int32($0)), "text": .string(String(repeating: "x", count: 100))]
    }
    let size = try #require(documents.first).byteCount
    let base = try await InMemoryDatabaseConnector(documents: [users: documents])
        .connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    // Through a read-only connection, which passes the budget on.
    let session = ReadOnlyDatabaseClient(base).cursorSession()
    let cursor = try await session.open(.find(FindQuery(filter: [:], limit: 0)), in: users, maxTimeMS: 1_000)
    let first = try await session.next(cursor, max: 100, maxBytes: size * 2 + 1)
    #expect(first.documents.map { $0["_id"] } == [.int32(0), .int32(1), .int32(2)] && !first.isExhausted)
    let rest = try await session.next(cursor, max: 100)  // no budget
    #expect(rest.documents.map { $0["_id"] } == [.int32(3), .int32(4)] && rest.isExhausted)
    await session.finish()
}
