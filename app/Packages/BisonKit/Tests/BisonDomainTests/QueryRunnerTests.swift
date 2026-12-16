import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

private func client() async throws -> any DatabaseClient {
    let documents: [BSONDocument] = (1...12).map { ["_id": .int32(Int32($0)), "status": $0 % 2 == 0 ? "paid" : "new"] }
    let connector = InMemoryDatabaseConnector(
        catalog: ["qa_shop": [CollectionInfo(name: "orders")]], documents: [orders: documents])
    return try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
}

@Test("find pages through results, honouring skip and an explicit limit", .spec("QRY-09"))
func findPaging() async throws {
    let runner = QueryRunner(pageSize: 5)
    let db = try await client()
    let all = try QueryStatementParser.parse("db.orders.find().sort({ _id: 1 })")
    #expect(
        try await runner.run(all, in: orders, client: db)
            == .documents(
                (1...5).map { ["_id": .int32(Int32($0)), "status": $0 % 2 == 0 ? "paid" : "new"] }, hasMore: true))
    guard case .documents(let last, let more) = try await runner.run(all, in: orders, client: db, offset: 10) else {
        Issue.record("expected documents")
        return
    }
    #expect(last.count == 2 && !more)
    let limited = try QueryStatementParser.parse("db.orders.find().sort({ _id: 1 }).skip(1).limit(7)")
    guard case .documents(let first, let moreLimited) = try await runner.run(limited, in: orders, client: db) else {
        Issue.record("expected documents")
        return
    }
    #expect(first.first?["_id"] == .int32(2) && first.count == 5 && moreLimited)
    guard case .documents(let rest, let moreRest) = try await runner.run(limited, in: orders, client: db, offset: 5)
    else {
        Issue.record("expected documents")
        return
    }
    #expect(rest.count == 2 && !moreRest)
    #expect(try await runner.run(limited, in: orders, client: db, offset: 7) == .documents([], hasMore: false))
}

@Test("aggregate, count and distinct", .spec("QRY-09"))
func otherStatements() async throws {
    let runner = QueryRunner(pageSize: 5)
    let db = try await client()
    #expect(
        try await runner.run(.count(collection: nil, filter: ["status": "paid"]), in: orders, client: db) == .count(6))
    // The in-memory engine has no $group; distinct runs against a real server in LiveDatabaseConnectorTests.
    let pipeline = QueryRunner.distinctPipeline(field: "status", filter: ["a": 1], limit: 6, skip: 2)
    #expect(
        pipeline.map { $0.keys.first ?? "" } == [
            "$match", "$project", "$unwind", "$group", "$sort", "$skip", "$limit", "$project",
        ])
    #expect(pipeline[1] == ["$project": ["_id": 0, "value": "$status"]] && pipeline[6] == ["$limit": .int64(6)])
    guard
        case .documents(let grouped, _) = try await runner.run(
            try QueryStatementParser.parse("[{ $match: { status: 'paid' } }, { $count: 'n' }]"), in: orders, client: db)
    else {
        Issue.record("expected documents")
        return
    }
    #expect(grouped == [["n": 6]])
    #expect(QueryResult.count(3).itemCount == 1)
    #expect(QueryResult.values(["a", "b"], hasMore: false).itemCount == 2)
}

@Test("pipelines that write are refused before anything runs", .spec("QRY-09"))
func writesRefused() async throws {
    let db = try await client()
    await #expect(throws: QueryRunner.Refusal.self) {
        _ = try await QueryRunner().run(
            .aggregate(collection: nil, pipeline: [["$out": "copy"]]), in: orders, client: db)
    }
}
