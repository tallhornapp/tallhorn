import BSONCore
import BisonDomain
import SuiteTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

private func client() async throws -> any DatabaseClient {
    try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
}

@Test("namespaces render as database.collection and pages report their 1-based range")
func namespaceAndRange() {
    #expect(ns.description == "qa_shop.orders")
    #expect(DocumentPage(documents: [[:], [:]], skip: 50, hasMore: true).range == 51...52)
    #expect(DocumentPage(documents: [], skip: 0, hasMore: false).range == nil)
}

@Test("find pages with look-ahead: hasMore until the last page", .spec("DOC-04"))
func paging() async throws {
    let c = try await client()
    let first = try await c.find(FindQuery(limit: 100), in: ns)
    #expect(first.documents.count == 100 && first.hasMore)
    let last = try await c.find(FindQuery(skip: 200, limit: 100), in: ns)
    #expect(last.documents.count == 40 && !last.hasMore)
    #expect(try await c.estimatedCount(of: ns) == 240)
    #expect(
        try await c.find(FindQuery(), in: MongoNamespace(database: "qa_empty", collection: "nothing_here")).documents
            .isEmpty)
}

@Test("in-memory filters, sorts and projections behave like their MongoDB counterparts for simple cases")
func queries() async throws {
    let c = try await client()
    let paid = try await c.find(FindQuery(filter: ["status": "paid"], limit: 500), in: ns)
    #expect(paid.documents.count == 48 && paid.documents.allSatisfy { $0["status"] == "paid" })

    let users = MongoNamespace(database: "qa_shop", collection: "users")
    let byAgeDesc = try await c.find(FindQuery(sort: ["email": -1], limit: 1), in: users)
    #expect(byAgeDesc.documents.first?["email"] == "user9@example.com")  // "@" sorts after "9"
    let asc = try await c.find(FindQuery(sort: ["createdAt": 1], limit: 1), in: users)
    #expect(asc.documents.first?["email"] == "user0@example.com")

    let projected = try await c.find(FindQuery(projection: ["email": 1], limit: 1), in: users)
    #expect(projected.documents.first?.keys == ["_id", "email"])
    let noID = try await c.find(FindQuery(projection: ["email": 1, "_id": 0], limit: 1), in: users)
    #expect(noID.documents.first?.keys == ["email"])
    #expect(try await c.find(FindQuery(sort: [:], limit: 1), in: users).documents.count == 1)
}

@Test("sample data covers every collection in the sample catalog that has documents")
func sampleData() {
    #expect(SampleData.documents.count == 5)
    #expect(
        SampleData.documents[MongoNamespace(database: "qa_types", collection: "all_types")]?.first?["int64"]
            == .int64(9_007_199_254_740_993))
}
