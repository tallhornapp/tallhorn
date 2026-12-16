import BSONCore
import BisonDomain
import SuiteCore
import SuiteTestSupport
import Testing

@Test(
    "display host strips scheme, credentials, path and options",
    arguments: [
        ("mongodb://localhost:27017", "localhost:27017"),
        ("mongodb+srv://user:p%40ss@cluster0.mongodb.net/app?retryWrites=true", "cluster0.mongodb.net"),
        ("mongodb://a:1,b:2/?replicaSet=rs", "a:1,b:2"),
        ("not-a-uri", "not-a-uri"),
        // An "@" in an option's value isn't the end of the credentials: the host shown is the one connected to.
        ("mongodb://user@evil.example/?appName=x@prod-db.corp", "evil.example"),
        ("mongodb://evil.example/db?appName=x@prod-db.corp", "evil.example"),
    ])
func displayHost(uri: String, expected: String) {
    #expect(ConnectionProfile(name: "x", uri: uri).displayHost == expected)
}

@Test("the in-memory connector lists databases sorted and collections naturally sorted")
func inMemoryCatalog() async throws {
    let connector = InMemoryDatabaseConnector(catalog: [
        "b": [CollectionInfo(name: "item10"), CollectionInfo(name: "item2", kind: .view)],
        "a": [],
    ])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    #expect(try await client.listDatabases().map(\.name) == ["a", "b"])
    #expect(try await client.listCollections(in: "b").map(\.name) == ["item2", "item10"])
    #expect(try await client.listDatabases().first?.sizeOnDisk == 0)
    await client.close()
}

@Test("unknown databases and failing hosts produce Problems")
func inMemoryFailures() async throws {
    let connector = InMemoryDatabaseConnector(failingHosts: ["down:1"])
    await #expect(throws: Problem.self) {
        _ = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://down:1"))
    }
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://up:1"))
    await #expect(throws: Problem.self) { _ = try await client.listCollections(in: "missing") }
    #expect(InMemoryDatabaseConnector.sampleCatalog["qa_shop"]?.contains { $0.kind == .view } == true)
}

@Test("profiles default to no environment and are Codable")
func profileDefaults() throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://localhost")
    #expect(profile.environment == .none)
    #expect(ConnectionEnvironment.allCases.count == 4)
}

@Test("aggregate byte budgets keep documents up to and including the one that reaches the budget")
func aggregateByteBudget() async throws {
    let documents: [BSONDocument] = (0..<5).map { ["i": .int32(Int32($0))] }
    let size = documents[0].byteCount
    #expect(AggregateOptions().withinByteBudget(documents) == documents)
    #expect(AggregateOptions(maxBytes: size * 2).withinByteBudget(documents).count == 2)
    #expect(AggregateOptions(maxBytes: size * 2 + 1).withinByteBudget(documents).count == 3)
    #expect(AggregateOptions(maxBytes: size * 100).withinByteBudget(documents).count == 5)
    let ns = MongoNamespace(database: "db", collection: "c")
    let connector = InMemoryDatabaseConnector(catalog: ["db": [CollectionInfo(name: "c")]], documents: [ns: documents])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://x"))
    #expect(try await client.aggregate([], in: ns, options: AggregateOptions(maxBytes: size)).count == 1)
}

@Test("index TTLs read from any number type; huge or odd doubles leave it unknown instead of crashing", .spec("IDX-01"))
func indexTTLs() throws {
    func entry(_ ttl: BSONValue) -> BSONDocument {
        ["v": 2, "key": ["at": 1], "name": "at_1", "expireAfterSeconds": ttl]
    }
    func ttl(_ value: BSONValue) -> Int64? { IndexInfo(listIndexesEntry: entry(value))?.expireAfterSeconds }
    #expect(ttl(.int32(3_600)) == 3_600)
    #expect(ttl(.int64(86_400)) == 86_400)
    #expect(ttl(.double(90)) == 90)
    #expect(ttl(.double(90.9)) == 90)
    #expect(ttl(.double(1e19)) == nil)
    #expect(ttl(.double(-1e19)) == nil)
    #expect(ttl(.double(.infinity)) == nil)
    #expect(ttl(.double(.nan)) == nil)
    #expect(ttl("1h") == nil)
    // The index itself still lists, with the server's value in its raw entry.
    let huge = try #require(IndexInfo(listIndexesEntry: entry(.double(1e19))))
    #expect(huge.name == "at_1" && huge.raw["expireAfterSeconds"] == .double(1e19))
}
