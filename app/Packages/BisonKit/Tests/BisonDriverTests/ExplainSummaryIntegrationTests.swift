import BSONCore
import BisonDomain
import Foundation
import MongoCore
import MongoTestSupport
import SuiteTestSupport
import Testing

@testable import BisonDriver

/// Real explains from the test cluster, through the summariser: the shapes the server actually sends today.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct ExplainSummaryIntegrationTests {
    @Test(
        "finds and aggregations on a real server summarise to the expected access, counts and verdict",
        .spec("EXP-01"))
    func realExplains() async throws {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let namespace = MongoNamespace(database: TestCluster.uniqueDatabaseName(), collection: "orders")
        let documents: [BSONDocument] = (0..<1_000).map {
            ["n": .int32(Int32($0)), "status": $0 % 3 == 0 ? "paid" : "new", "createdAt": .date(Int64($0) * 1_000)]
        }
        _ = try await client.insert(documents, into: namespace)
        _ = try await client.createIndex(keys: ["status": 1, "createdAt": -1], options: [:], in: namespace)
        let en = Locale(identifier: "en_US")
        func summary(_ target: ExplainTarget) async throws -> ExplainSummary {
            ExplainSummarizer.summarize(try await client.explain(target, in: namespace), locale: en)
        }

        let indexed = try await summary(
            .find(FindQuery(filter: ["status": "paid"], sort: ["createdAt": -1], limit: 12)))
        #expect(indexed.access.indexName == "status_1_createdAt_-1")
        #expect(indexed.planDescription == "IXSCAN {status: 1, createdAt: -1}")
        #expect(indexed.returned == 12 && indexed.keysExamined == 12)
        #expect(indexed.verdict.rating == .good && !indexed.hasBlockingSort)

        let scan = try await summary(.find(FindQuery(filter: ["n": ["$gte": 990]], limit: 0)))
        #expect(scan.access == .collectionScan)
        #expect(scan.docsExamined == 1_000 && scan.returned == 10)
        #expect(scan.verdict.rating == .poor)
        #expect(scan.verdict.reasons.first == "COLLSCAN over 1,000 documents to return 10")

        let sorted = try await summary(.find(FindQuery(filter: [:], sort: ["n": -1], limit: 5)))
        #expect(sorted.hasBlockingSort && sorted.planDescription == "COLLSCAN + SORT")

        let grouped = try await summary(
            .aggregate([["$match": ["status": "paid"]], ["$group": ["_id": "$status", "count": ["$sum": 1]]]]))
        #expect(grouped.access.indexName == "status_1_createdAt_-1")
        #expect(grouped.returned == 1 && grouped.matched == 334)
        #expect(grouped.verdict.rating == .good)

        let counted = try await summary(.aggregate([["$group": ["_id": "$n"]], ["$sort": ["_id": 1]]]))
        #expect(counted.access == .collectionScan && counted.hasBlockingSort)
        #expect(counted.returned == 1_000)

        let pool = try await MongoPool.open(uri: cluster.uri)
        _ = try await pool.command(["dropDatabase": 1], database: namespace.database)
        await pool.close()
        await client.close()
    }
}
