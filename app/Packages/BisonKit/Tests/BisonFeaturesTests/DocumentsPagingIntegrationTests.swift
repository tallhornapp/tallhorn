import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

/// Keyset paging against a real server (DOC-04): MongoDB sorts mixed `_id` types by bracket, and `$gt`/`$lt` only
/// match inside one bracket, which the in-memory engine doesn't model.
@Suite(.integrationOnly, .serialized)
struct DocumentsPagingIntegrationTests {
    /// Pages through `model` from its first page and returns every `_id` it showed, in order.
    private func pageThrough(_ model: DocumentsModel) async -> [BSONValue] {
        var seen: [BSONValue] = []
        await model.run()
        while true {
            seen += model.lastPage?.documents.compactMap { $0["_id"] } ?? []
            guard model.canGoToNextPage else { return seen }
            await model.nextPage()
        }
    }

    @Test(
        "keyset paging reaches every document when _id types are mixed, ascending and descending",
        .spec("DOC-04"), .tags(.integration))
    func mixedIDTypes() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let namespace = MongoNamespace(database: database, collection: "mixed")
        let setup = try await MongoPool.open(uri: cluster.uri)
        let ids: [BSONValue] = [
            .minKey, .null, .int32(1), .int64(2), .double(2.5), "a", "b", "c", .document(["k": 1]),
            .binary(BSONBinary(subtype: 0, data: [1, 2])),
            .objectId(try #require(ObjectId(hex: String(repeating: "1", count: 24)))),
            .objectId(try #require(ObjectId(hex: String(repeating: "2", count: 24)))), .bool(false), .bool(true),
            .date(0), .date(1_000), .timestamp(BSONTimestamp(t: 1, i: 1)), .maxKey,
        ]
        _ = try await client.insert(
            ids.enumerated().map { index, id in ["_id": id, "n": .int32(Int32(index))] }, into: namespace)
        let serverOrder = try await client.find(FindQuery(sort: ["_id": 1], limit: 100), in: namespace).documents
            .compactMap { $0["_id"] }
        #expect(serverOrder.count == ids.count)

        // Two per page puts page boundaries between brackets (after the last string, the last number, …).
        let ascending = DocumentsModel(namespace: namespace, client: client, pageSize: 2)
        ascending.draft.sort = "{_id: 1}"
        let up = await pageThrough(ascending)
        #expect(ascending.usesKeysetPaging)
        #expect(up == serverOrder)

        let descending = DocumentsModel(namespace: namespace, client: client, pageSize: 2)
        descending.draft.sort = "{_id: -1}"
        #expect(await pageThrough(descending) == Array(serverOrder.reversed()))

        // With a filter the range joins it under $and.
        let filtered = DocumentsModel(namespace: namespace, client: client, pageSize: 3)
        filtered.draft = QueryDraft(filter: "{n: {$gte: 2}}", sort: "{_id: 1}")
        #expect(
            await pageThrough(filtered) == serverOrder.filter { id in ids.firstIndex(of: id).map { $0 >= 2 } ?? false })

        _ = try await setup.command(["dropDatabase": 1], database: database)
        await client.close()
    }

    @Test(
        "with a collation, paging moves on by position past ids that compare equal", .spec("DOC-04"),
        .tags(.integration))
    func collationPaging() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = TestCluster.uniqueDatabaseName()
        let namespace = MongoNamespace(database: database, collection: "cased")
        let setup = try await MongoPool.open(uri: cluster.uri)
        let ids: [BSONValue] = ["a", "A", "b", "B", "c", "C"]
        _ = try await client.insert(ids.map { ["_id": $0] }, into: namespace)

        // Case-insensitive: "a" and "A" compare equal, so `_id > "a"` dropped "A" (and "B", "C") and paging stopped
        // after three. By position every page moves on one document. (Which of two equal ids comes first is up to
        // the server, as with any sort on a key that isn't unique, so the test counts rather than compares.)
        let model = DocumentsModel(namespace: namespace, client: client, pageSize: 1)
        model.draft = QueryDraft(sort: "{_id: 1}", collation: "{locale: 'en', strength: 2}")
        let seen = await pageThrough(model)
        #expect(!model.usesKeysetPaging)
        #expect(seen.count == ids.count)

        _ = try await setup.command(["dropDatabase": 1], database: database)
        await client.close()
    }
}
