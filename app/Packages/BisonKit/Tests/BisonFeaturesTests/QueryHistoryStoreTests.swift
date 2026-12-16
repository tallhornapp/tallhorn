import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import GRDB
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Testing

private let connection = UUID(uuidString: "00000000-0000-0000-0000-00000000000A") ?? UUID()
private let users = MongoNamespace(database: "app", collection: "users")
private let orders = MongoNamespace(database: "app", collection: "orders")

private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + seconds) }

private func find(
    _ filter: String, in namespace: MongoNamespace = users, connection id: UUID = connection, at time: Double = 0,
    count: Int? = nil
) -> QueryHistoryEntry {
    .find(connectionID: id, namespace: namespace, filter: filter, executedAt: at(time), resultCount: count)
}

enum StoreKind: String, CaseIterable, CustomTestStringConvertible {
    case stored, inMemory
    var testDescription: String { rawValue }

    func make(retention: Int = StoredQueryHistory.defaultRetention) throws -> any QueryHistoryStore {
        switch self {
        case .stored: try StoredQueryHistory.inMemory(retention: retention)
        case .inMemory: InMemoryQueryHistory(retention: retention)
        }
    }
}

private func list(
    _ store: any QueryHistoryStore, _ namespace: MongoNamespace = users, search: String = "", limit: Int = 100
) async throws -> [String] {
    try await store.entries(connection: connection, namespace: namespace, search: search, limit: limit).map(\.filter)
}

// MARK: - Behaviour shared by the SQLite store and the in-memory fake

@Test("re-running the latest query updates it instead of adding a row", .spec("QRY-04"), arguments: StoreKind.allCases)
func repeatedRunsAreDeduplicated(kind: StoreKind) async throws {
    let store = try kind.make()
    let first = try await store.record(find("{a: 1}", at: 0, count: 1))
    try await store.setPinned(true, id: first.id)
    let again = try await store.record(find("{ a : 1 }", at: 10, count: 7))

    #expect(again.id == first.id)
    #expect(again.isPinned)
    let entries = try await store.entries(connection: connection, namespace: users, search: "", limit: 10)
    #expect(entries.count == 1)
    #expect(entries.first?.executedAt == at(10))
    #expect(entries.first?.resultCount == 7)
    #expect(entries.first?.filter == "{ a : 1 }")  // the latest text as typed
}

@Test("only consecutive repeats merge; A, B, A keeps both A runs", .spec("QRY-04"), arguments: StoreKind.allCases)
func nonConsecutiveRepeatsAreKept(kind: StoreKind) async throws {
    let store = try kind.make()
    try await store.record(find("{a: 1}", at: 0))
    try await store.record(find("{b: 1}", at: 1))
    try await store.record(find("{a: 1}", at: 2))
    #expect(try await list(store) == ["{a: 1}", "{b: 1}", "{a: 1}"])
}

@Test("pinned entries come first, then newest first", .spec("QRY-04"), arguments: StoreKind.allCases)
func pinnedFirstThenNewest(kind: StoreKind) async throws {
    let store = try kind.make()
    let old = try await store.record(find("{old: 1}", at: 0))
    try await store.record(find("{mid: 1}", at: 1))
    try await store.record(find("{new: 1}", at: 2))
    try await store.setPinned(true, id: old.id)
    #expect(try await list(store) == ["{old: 1}", "{new: 1}", "{mid: 1}"])
    #expect(try await list(store, limit: 2) == ["{old: 1}", "{new: 1}"])

    try await store.setPinned(false, id: old.id)
    #expect(try await list(store) == ["{new: 1}", "{mid: 1}", "{old: 1}"])
}

@Test("history is separate per collection and per connection", .spec("QRY-04"), arguments: StoreKind.allCases)
func namespacesAreIsolated(kind: StoreKind) async throws {
    let store = try kind.make()
    let other = UUID()
    try await store.record(find("{u: 1}", in: users))
    try await store.record(find("{o: 1}", in: orders))
    try await store.record(find("{x: 1}", in: users, connection: other))
    // The same text in another namespace is not a repeat of this one's latest entry.
    try await store.record(find("{o: 1}", in: users, at: 1))

    #expect(try await list(store, users) == ["{o: 1}", "{u: 1}"])
    #expect(try await list(store, orders) == ["{o: 1}"])
    #expect(
        try await store.entries(connection: other, namespace: users, search: "", limit: 10).map(\.filter) == ["{x: 1}"])
    #expect(try await list(store, users, search: "x").isEmpty)
}

@Test(
    "each collection keeps at most N unpinned entries; pinned ones never expire", .spec("QRY-04"),
    arguments: StoreKind.allCases)
func retentionDropsOldestUnpinned(kind: StoreKind) async throws {
    let store = try kind.make(retention: 3)
    let pinned = try await store.record(find("{p: 0}", at: 0))
    try await store.setPinned(true, id: pinned.id)
    for i in 1...5 { try await store.record(find("{q: \(i)}", at: Double(i))) }
    try await store.record(find("{elsewhere: 1}", in: orders, at: 9))

    #expect(try await list(store) == ["{p: 0}", "{q: 5}", "{q: 4}", "{q: 3}"])
    #expect(try await list(store, orders) == ["{elsewhere: 1}"])
}

@Test(
    "delete and clear remove entries; clear keeps pinned unless asked", .spec("QRY-04"), arguments: StoreKind.allCases)
func deleteAndClear(kind: StoreKind) async throws {
    let store = try kind.make()
    let a = try await store.record(find("{a: 1}", at: 0))
    let b = try await store.record(find("{b: 1}", at: 1))
    try await store.record(find("{c: 1}", at: 2))
    try await store.record(find("{o: 1}", in: orders))
    try await store.setPinned(true, id: b.id)

    try await store.delete(a.id)
    #expect(try await list(store) == ["{b: 1}", "{c: 1}"])

    try await store.clear(connection: connection, namespace: users)
    #expect(try await list(store) == ["{b: 1}"])
    #expect(try await list(store, orders) == ["{o: 1}"])

    try await store.clear(connection: connection, namespace: nil, includingPinned: true)
    #expect(try await list(store).isEmpty)
    #expect(try await list(store, orders).isEmpty)
}

@Test("search matches word prefixes across the query fields", .spec("QRY-04"), arguments: StoreKind.allCases)
func searchMatchesPrefixes(kind: StoreKind) async throws {
    let store = try kind.make()
    try await store.record(find(#"{age: {$gt: 21}, name: "Ada Lovelace"}"#, at: 0))
    try await store.record(
        .find(connectionID: connection, namespace: users, filter: "{}", sort: "{createdAt: -1}", executedAt: at(1)))
    try await store.record(
        .aggregate(
            connectionID: connection, namespace: users, pipeline: "[{$group: {_id: '$city'}}]", executedAt: at(2)))

    #expect(try await list(store, search: "love").count == 1)
    #expect(try await list(store, search: "created") == ["{}"])
    #expect(try await list(store, search: "grou cit").count == 1)
    #expect(try await list(store, search: "age ada").count == 1)
    #expect(try await list(store, search: "age city").isEmpty)
    #expect(try await list(store, search: "   ").count == 3)
}

// MARK: - SQLite specifics

@Test(
    "search input with FTS5 syntax is treated as text",
    .spec("QRY-04"),
    arguments: [
        ("$gt", 1), (#""$gt""#, 1), ("gt*", 1), ("*", 3), ("\"", 3), ("a OR b", 0), ("NOT", 1), ("status:", 1),
        ("{\"status\": \"A\"}", 1), ("'", 3), ("(", 3), ("^st", 1), ("NEAR(age", 0),
    ])
func searchWithSpecialCharacters(input: String, expected: Int) async throws {
    let store = try StoredQueryHistory.inMemory()
    try await store.record(find(#"{age: {$gt: 21}}"#, at: 0))
    try await store.record(find(#"{status: "A", note: "NOT done"}"#, at: 1))
    try await store.record(find("{}", at: 2))
    #expect(try await list(store, search: input).count == expected)
}

@Test("durations, counts and every text field round-trip", .spec("QRY-04"))
func fieldsRoundTrip() async throws {
    let store = try StoredQueryHistory.inMemory()
    let entry = QueryHistoryEntry(
        connectionID: connection, namespace: users, kind: .find, filter: "{a: 1}", projection: "{b: 1}",
        sort: "{c: -1}", collation: "{locale: 'fr'}", limit: "20", skip: "40", executedAt: at(5),
        duration: .microseconds(1_234_567), resultCount: 99)
    try await store.record(entry)
    try await store.record(.aggregate(connectionID: connection, namespace: users, pipeline: "[]", executedAt: at(6)))

    let loaded = try await store.entries(connection: connection, namespace: users, search: "", limit: 10)
    #expect(loaded.last == entry)
    #expect(loaded.first?.kind == .aggregate)
    #expect(loaded.first?.duration == nil && loaded.first?.resultCount == nil)
    #expect(try await list(store, search: "fr").count == 1)  // collation is searchable
}

@Test("unreadable rows are skipped; unknown ids are ignored", .spec("QRY-04"))
func corruptRowsAndUnknownIDs() async throws {
    let database = try AppDatabase.inMemory(migrations: StoredQueryHistory.migrations)
    let store = StoredQueryHistory(database: database)
    try await store.record(find("{ok: 1}"))
    let arguments: StatementArguments = [
        connection.uuidString, at(1), UUID().uuidString, connection.uuidString, at(2),
    ]
    try database.write { db in
        try db.execute(
            sql: """
                INSERT INTO queryHistory (id, connectionID, databaseName, collectionName, kind, fingerprint, executedAt)
                VALUES ('not-a-uuid', ?, 'app', 'users', 'find', 'x', ?), (?, ?, 'app', 'users', 'mapReduce', 'y', ?)
                """,
            arguments: arguments)
    }
    #expect(try await list(store) == ["{ok: 1}"])
    try await store.setPinned(true, id: UUID())
    try await store.delete(UUID())
    #expect(try await list(store) == ["{ok: 1}"])
    #expect(try await list(store, limit: -1).isEmpty)
}

@Test("recording the same id twice fails instead of overwriting")
func duplicateIDFails() async throws {
    let store = try StoredQueryHistory.inMemory()
    let entry = find("{a: 1}")
    try await store.record(entry)
    var clash = find("{b: 1}", at: 1)
    clash.id = entry.id
    await #expect(throws: DatabaseError.self) { try await store.record(clash) }
}

@Test("migrations combine with the connection store's in one database", .spec("QRY-04"))
func combinedMigrationsOnFreshDatabase() async throws {
    let database = try AppDatabase.inMemory(
        migrations: StoredConnectionRepository.migrations + StoredQueryHistory.migrations)
    #expect(
        try database.appliedMigrations() == [
            "v1-connection", "v2-connection-details", "v3-agent-databases", "v4-connection-file-bookmarks",
            "v5-connection-ssh", "v1-query-history",
        ])
    let store = StoredQueryHistory(database: database)
    try await store.record(find("{a: 1}"))
    #expect(try await list(store) == ["{a: 1}"])
}

@Test(
    "an existing database with saved connections gains query history and keeps its data", .spec("QRY-04"),
    .tags(.integration), .integrationOnly)
func migratesExistingDatabase() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bison-history-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("Tallhorn.sqlite")

    do {
        let repository = try StoredConnectionRepository(url: url, keychain: InMemoryKeychainClient())
        try repository.save(ConnectionProfile(name: "Kept", uri: "mongodb://kept"))
    }
    let database = try AppDatabase(
        url: url, migrations: StoredConnectionRepository.migrations + StoredQueryHistory.migrations)
    #expect(try database.appliedMigrations().last == "v1-query-history")
    let repository = StoredConnectionRepository(database: database, keychain: InMemoryKeychainClient())
    #expect(try repository.loadAll().map(\.name) == ["Kept"])
    let store = StoredQueryHistory(database: database)
    try await store.record(find(#"{name: "Kept"}"#))
    #expect(try await list(store, search: "kept").count == 1)
}
