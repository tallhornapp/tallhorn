import BSONCore
import BisonDomain
import SuiteTestSupport
import Testing

@Test("the query bar compiles to exact BSON in every field", .spec("QRY-01"))
func compilesAllFields() throws {
    let draft = QueryDraft(
        filter: "{ status: 'paid', total: { $gt: NumberDecimal('10.50') } } // paid only",
        projection: "{ _id: 0, status: 1 }", sort: "{ createdAt: -1 }", collation: "{ locale: 'en', strength: 2 }",
        limit: " 100 ", skip: "1_000")
    let query = try QueryCompiler.compile(draft).get()
    #expect(query.filter["status"] == .string("paid"))
    #expect(query.filter[path: "total.$gt"] == .decimal128(Decimal128("10.50")!))
    #expect(query.projection?["_id"] == .int32(0))
    #expect(query.sort?["createdAt"] == .int32(-1))
    #expect(query.collation?["strength"] == .int32(2))
    #expect(query.limit == 100 && query.skip == 1000)
}

@Test("empty fields mean no constraint; limit 0 means no limit")
func emptyFields() throws {
    let query = try QueryCompiler.compile(QueryDraft(filter: "  ", projection: "{}", limit: "0")).get()
    #expect(query == CompiledQuery())
    #expect(QueryDraft().isEmpty && !QueryDraft(skip: "1").isEmpty)
}

@Test("every broken field reports its error and position at once", .spec("QRY-02"))
func errorsWithPositions() {
    let draft = QueryDraft(filter: "{ a: }", sort: "{ b: 1 ", limit: "  ten", skip: "-1")
    guard case .failure(let failure) = QueryCompiler.compile(draft) else {
        Issue.record("expected errors")
        return
    }
    #expect(failure.errors.map(\.field) == [.filter, .sort, .limit, .skip])
    #expect(failure.errors[0].range.lowerBound == 5)
    #expect(failure.errors[2].range == 2..<5)
    #expect(failure.errors[2].message.contains("whole number"))
}

@Test("keyset paging applies only to a sort on _id alone", .spec("DOC-04"))
func keysetDirection() throws {
    func direction(_ sort: String) throws -> Int? {
        try QueryCompiler.compile(QueryDraft(sort: sort)).get().keysetDirection
    }
    #expect(try direction("{_id: 1}") == 1)
    #expect(try direction("{_id: -1}") == -1)
    #expect(try direction("{_id: NumberLong(1)}") == 1)
    #expect(try direction("{_id: 1.0}") == 1)
    #expect(try direction("") == nil)
    #expect(try direction("{name: 1}") == nil)
    #expect(try direction("{_id: 1, name: 1}") == nil)
    #expect(try direction("{_id: 'text'}") == nil)
}

@Test("drafts round-trip through a tab's stored text and expose each field")
func draftStorage() {
    var draft = QueryDraft(filter: "{a: 1}", limit: "5")
    #expect(QueryDraft(textByField: draft.textByField) == draft)
    #expect(draft.textByField == ["filter": "{a: 1}", "limit": "5"])
    for field in QueryField.allCases {
        draft[field] = field.rawValue
        #expect(draft[field] == field.rawValue)
        #expect(!field.title.isEmpty)
    }
    #expect(QueryField.limit.isDocument == false && QueryField.sort.isDocument)
}

@Test("the in-memory engine evaluates comparison and logical operators")
func inMemoryOperators() async throws {
    let client = try await InMemoryDatabaseConnector().connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let orders = MongoNamespace(database: "qa_shop", collection: "orders")
    func count(_ filter: String) async throws -> Int64 {
        try await client.count(try ShellParser().parseDocument(filter), in: orders, maxTimeMS: 1000)
    }
    #expect(try await count("{}") == 240)
    #expect(try await count("{status: 'paid'}") == 48)
    #expect(try await count("{status: {$in: ['paid', 'new']}}") == 96)
    #expect(try await count("{status: {$nin: ['paid', 'new']}}") == 144)
    #expect(try await count("{status: {$ne: 'paid'}}") == 192)
    #expect(try await count("{$or: [{status: 'paid'}, {status: 'new'}]}") == 96)
    #expect(try await count("{$and: [{status: 'paid'}, {userEmail: 'user1@example.com'}]}") == 2)
    #expect(try await count("{$nor: [{status: 'paid'}]}") == 192)
    #expect(try await count("{'items.0.sku': 'SKU-0'}") == 240)
    #expect(try await count("{missing: {$exists: false}}") == 240)
    #expect(try await count("{status: {$exists: true}}") == 240)
    #expect(
        try await count("{createdAt: {$gte: ISODate('2026-01-01T02:00:00Z'), $lt: ISODate('2026-01-01T03:00:00Z')}}")
            == 60)
    #expect(try await count("{status: {$gt: 'paid'}}") == 96)
    #expect(try await count("{status: {$lte: 'failed'}}") == 48)
    #expect(try await count("{status: {$bogus: 1}}") == 0)
    #expect(try await count("{$and: 'not an array'}") == 240)
}
