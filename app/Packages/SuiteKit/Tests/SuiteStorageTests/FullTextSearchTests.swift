import Foundation
import GRDB
import SuiteStorage
import Testing

@Test(
    "free text becomes quoted prefix phrases",
    arguments: [
        ("age", #""age"*"#),
        ("  age   name ", #""age"* "name"*"#),
        ("$gt", #""$gt"*"#),
        (#"say "hi""#, #""say"* """hi"""*"#),
        ("a OR b", #""a"* "OR"* "b"*"#),
        ("NEAR(x y)", #""NEAR(x"* "y)"*"#),
        ("col:value ^start -neg", #""col:value"* "^start"* "-neg"*"#),
        ("Ünïcødé", #""Ünïcødé"*"#),
    ])
func patternQuotesEveryWord(input: String, expected: String) {
    #expect(FullTextSearch.pattern(for: input) == expected)
}

@Test("input without letters or digits yields no pattern", arguments: ["", "   ", "*", "\" ' *", "$ {} []", "\n\t"])
func patternForPunctuationOnly(input: String) {
    #expect(FullTextSearch.pattern(for: input) == nil)
}

@Test("words without letters or digits are dropped from a longer query")
func patternDropsPunctuationWords() {
    #expect(FullTextSearch.pattern(for: "* age \"") == #""age"*"#)
}

private let migrations = [
    AppDatabase.Migration("v1-note") { db in
        try db.create(table: "note") { t in
            t.autoIncrementedPrimaryKey("seq")
            t.column("title", .text).notNull()
            t.column("body", .text).notNull()
            t.column("stamp", .integer).notNull().defaults(to: 0)
        }
        try db.execute(sql: "INSERT INTO note (title, body) VALUES ('before index', 'already here')")
    },
    AppDatabase.Migration("v2-note-fts") { db in
        try FullTextSearch.createExternalContentIndex(
            "note_fts", on: "note", rowID: "seq", columns: ["title", "body"], in: db)
    },
]

private func search(_ database: AppDatabase, _ text: String) throws -> [String] {
    guard let pattern = FullTextSearch.pattern(for: text) else { return [] }
    return try database.read { db in
        try String.fetchAll(
            db,
            sql: "SELECT title FROM note WHERE seq IN (SELECT rowid FROM note_fts WHERE note_fts MATCH ?) ORDER BY seq",
            arguments: [pattern])
    }
}

@Test("the index covers rows that existed before it and follows inserts, updates and deletes")
func indexStaysInSync() async throws {
    let database = try AppDatabase.inMemory(migrations: migrations)
    #expect(try search(database, "alre") == ["before index"])

    try await database.asyncWrite { db in
        try db.execute(sql: #"INSERT INTO note (title, body) VALUES ('filter', '{"age": {"$gt": 21}}')"#)
        try db.execute(sql: "INSERT INTO note (title, body) VALUES ('other', 'Crème brûlée')")
    }
    #expect(try search(database, "$gt") == ["filter"])
    #expect(try search(database, "AGE 2") == ["filter"])
    #expect(try search(database, "creme brul") == ["other"])
    #expect(try search(database, "age creme").isEmpty)

    try database.write { db in try db.execute(sql: "UPDATE note SET body = 'renamed' WHERE title = 'other'") }
    #expect(try search(database, "creme").isEmpty)
    #expect(try search(database, "renam") == ["other"])

    // Updates of unindexed columns leave the index alone (and must not corrupt it).
    try database.write { db in try db.execute(sql: "UPDATE note SET stamp = 1") }
    #expect(try search(database, "renam") == ["other"])

    try database.write { db in try db.execute(sql: "DELETE FROM note WHERE title = 'filter'") }
    #expect(try search(database, "gt").isEmpty)
    let count = try await database.asyncRead { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM note") }
    #expect(count == 2)
}

@Test("hostile input is matched as text, never parsed as FTS5 syntax")
func hostileInputNeverFails() throws {
    let database = try AppDatabase.inMemory(migrations: migrations)
    for input in [
        #"""#, "\"\"\"", "*", "a*b", "NOT", "a AND", "OR b", "(", ")", "title:x", "^", "NEAR(", "'", "-", "+",
    ] {
        #expect(throws: Never.self) { _ = try search(database, input) }
    }
    try database.write { db in try db.execute(sql: "INSERT INTO note (title, body) VALUES ('ops', 'NOT and OR')") }
    #expect(try search(database, "NOT OR") == ["ops"])
}
