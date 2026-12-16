import Foundation
import GRDB
import SuiteStorage
import SuiteTestSupport
import Testing

private let migrations = [
    AppDatabase.Migration("v1-create-item") { db in
        try db.create(table: "item") { t in
            t.primaryKey("id", .text)
            t.column("name", .text).notNull()
        }
    },
    AppDatabase.Migration("v2-add-note") { db in
        try db.alter(table: "item") { t in t.add(column: "note", .text) }
    },
]

@Test("in-memory databases apply migrations in order")
func inMemoryMigrations() throws {
    let database = try AppDatabase.inMemory(migrations: migrations)
    #expect(try database.appliedMigrations() == ["v1-create-item", "v2-add-note"])
    try database.write { db in try db.execute(sql: "INSERT INTO item (id, name, note) VALUES ('1', 'a', 'n')") }
    #expect(try database.read { db in try String.fetchOne(db, sql: "SELECT note FROM item") } == "n")
}

@Test("on-disk databases persist, reopen, and only run new migrations", .tags(.integration), .integrationOnly)
func onDiskReopen() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("appdb-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("nested/app.sqlite")

    do {
        let first = try AppDatabase(url: url, migrations: Array(migrations.prefix(1)))
        try first.write { db in try db.execute(sql: "INSERT INTO item (id, name) VALUES ('1', 'kept')") }
    }
    let reopened = try AppDatabase(url: url, migrations: migrations)
    #expect(try reopened.appliedMigrations() == ["v1-create-item", "v2-add-note"])
    #expect(try reopened.read { db in try String.fetchOne(db, sql: "SELECT name FROM item") } == "kept")
}

@Test("a failing migration surfaces its error")
func failingMigration() {
    let broken = [AppDatabase.Migration("bad") { db in try db.execute(sql: "NOT SQL") }]
    #expect(throws: (any Error).self) { _ = try AppDatabase.inMemory(migrations: broken) }
}
