import Foundation
import GRDB
import MCPAudit
import MCPCore
import MCPPolicy
import MCPWire
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

/// A settable wall clock.
final class WallClock: Sendable {
    private let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { date.withLock { $0 } }
    func advance(days: Double) { date.withLock { $0 = $0.addingTimeInterval(days * 86_400) } }
    var provider: @Sendable () -> Date { { self.now } }
}

private func makeStore(clock: WallClock = WallClock()) throws -> AuditStore {
    AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations), now: clock.provider)
}

private func record(
    _ client: String, _ decision: AuditDecision, at date: Date, connection: String? = "c1", arguments: String? = nil
) -> AuditRecord {
    AuditRecord(
        timestamp: date, clientName: client, clientVersion: "1.0", transport: "http", connectionID: connection,
        namespace: "db.coll", method: "tools/call", tool: "find", arguments: arguments, decision: decision,
        itemCount: 5, durationMilliseconds: 12, errorCode: decision == .error ? "timeout" : nil)
}

@Test("records round-trip and come back newest first, filtered", .spec("MCP-40", "MCP-41"))
func appendAndQuery() async throws {
    let clock = WallClock()
    let store = try makeStore(clock: clock)
    let base = clock.now
    let first = try await store.append(record("Claude Code", .allowed, at: base))
    #expect(first.id != nil)
    try await store.append(record("Cursor", .deniedByPolicy, at: base.addingTimeInterval(1), connection: "c2"))
    try await store.append(record("Claude Code", .error, at: base.addingTimeInterval(2)))
    try await store.append(record("Claude Code", .confirmed, at: base.addingTimeInterval(3.5), connection: nil))

    let all = try await store.records()
    #expect(all.map(\.decision) == [.confirmed, .error, .deniedByPolicy, .allowed])
    #expect(all.last == first)
    #expect(all[0].timestamp == base.addingTimeInterval(3.5))
    #expect(all[1].errorCode == "timeout" && all[1].itemCount == 5 && all[1].durationMilliseconds == 12)

    #expect(try await store.records(matching: AuditQuery(clientName: "Cursor")).count == 1)
    // Part of the name, any case.
    #expect(try await store.records(matching: AuditQuery(clientName: "claude")).count == 3)
    #expect(try await store.records(matching: AuditQuery(clientName: "CODE")).count == 3)
    #expect(try await store.records(matching: AuditQuery(clientName: "Windsurf")).isEmpty)
    #expect(try await store.records(matching: AuditQuery(connectionID: "c1")).count == 2)
    #expect(try await store.count(matching: AuditQuery(decisions: [.error, .allowed])) == 2)
    let window = AuditQuery(from: base.addingTimeInterval(1), until: base.addingTimeInterval(3))
    #expect(try await store.records(matching: window).map(\.clientName) == ["Claude Code", "Cursor"])
    #expect(try await store.records(matching: AuditQuery(limit: 1, offset: 1)).map(\.decision) == [.error])
    #expect(try await store.count() == 4)
}

@Test("the table is append-only: updates and deletes are refused outside retention")
func appendOnly() async throws {
    let database = try AppDatabase.inMemory(migrations: AuditStore.migrations)
    let store = AuditStore(database: database)
    try await store.append(record("a", .allowed, at: Date()))
    #expect(throws: (any Error).self) {
        try database.write { db in try db.execute(sql: "UPDATE mcp_audit_event SET client_name = 'x'") }
    }
    #expect(throws: (any Error).self) {
        try database.write { db in try db.execute(sql: "DELETE FROM mcp_audit_event") }
    }
    #expect(try await store.count() == 1)
    #expect(try database.appliedMigrations() == ["mcp-audit-v1"])
}

@Test("retention purges only records older than the window, on the injected clock", .spec("MCP-41"))
func retention() async throws {
    let clock = WallClock()
    let store = try makeStore(clock: clock)
    try await store.append(record("old", .allowed, at: clock.now))
    clock.advance(days: 60)
    try await store.append(record("recent", .allowed, at: clock.now))
    clock.advance(days: 31)
    #expect(try await store.purge() == 1)
    #expect(try await store.records().map(\.clientName) == ["recent"])
    #expect(try await store.purge(olderThan: .seconds(86_400 * 40)) == 0)
    #expect(try await store.purge(olderThan: .seconds(86_400)) == 1)
    #expect(try await store.count() == 0)
    // The guard is re-armed after a purge.
    try await store.append(record("new", .allowed, at: clock.now))
    #expect(AuditStore.defaultRetention == .seconds(90 * 86_400))
}

@Test("arguments are capped at 4 KB on a character boundary")
func argumentTruncation() async throws {
    let store = try makeStore()
    let long = String(repeating: "é", count: 3000)
    let stored = try await store.append(record("a", .allowed, at: Date(), arguments: long))
    let arguments = try #require(stored.arguments)
    #expect(arguments.utf8.count <= AuditStore.argumentLimit)
    #expect(arguments.hasSuffix("…[truncated]"))
    #expect(try await store.records().first?.arguments == arguments)
    #expect(AuditStore.truncate("short", limit: 10) == "short")
    #expect(AuditStore.truncate("abcdef", limit: 3) == "…[truncated]")
}

@Test("CSV export quotes fields and defuses formulas", .spec("MCP-41"))
func csvExport() async throws {
    let clock = WallClock()
    let store = try makeStore(clock: clock)
    try await store.append(
        record("=HYPERLINK(\"x\")", .rejectedByUser, at: clock.now, arguments: #"{"a":"b,c"}"#))
    let csv = try await store.exportCSV()
    let lines = csv.components(separatedBy: "\r\n")
    #expect(lines[0] == AuditCSV.header.joined(separator: ","))
    #expect(lines[1].hasPrefix("2027-01-15T08:00:00.000Z,"))
    #expect(lines[1].contains(#""'=HYPERLINK(""x"")""#))
    #expect(lines[1].contains(#""{""a"":""b,c""}""#))
    #expect(lines[1].contains(",rejectedByUser,5,12,"))
    #expect(lines.count == 3 && lines[2].isEmpty)
    #expect(AuditCSV.escape("plain") == "plain")
    #expect(AuditCSV.escape("-1") == "'-1")
    #expect(AuditCSV.escape("line\nbreak") == "\"line\nbreak\"")
    #expect(AuditCSV.render([]) == AuditCSV.header.joined(separator: ",") + "\r\n")
}

@Test("unknown decisions read back as error")
func unknownDecision() async throws {
    let database = try AppDatabase.inMemory(migrations: AuditStore.migrations)
    try database.write { db in
        try db.execute(
            sql: """
                INSERT INTO mcp_audit_event (ts, client_name, transport, method, decision, duration_ms)
                VALUES (0, 'x', 'http', 'ping', 'mystery', 0)
                """)
    }
    #expect(try await AuditStore(database: database).records().first?.decision == .error)
}

@Test("a CRLF inside a field is quoted, so a client name can't forge a row in the export")
func crlfIsQuoted() {
    #expect(AuditCSV.escape("a\r\nb") == "\"a\r\nb\"")
    #expect(AuditCSV.escape("x\r\n2026-01-01,trusted") == "\"x\r\n2026-01-01,trusted\"")
}

@Test("what agents choose is stored bounded and drawn as plain lines and blocks", .spec("MCP-40", "MCP-41"))
func agentTextIsBoundedAndSafeToDraw() async throws {
    let store = try makeStore()
    let stacked = "f" + String(repeating: "\u{0301}", count: 200) + "ind\u{202E}gnp"
    let stored = try await store.append(
        AuditRecord(
            timestamp: Date(timeIntervalSince1970: 1), clientName: String(repeating: "c", count: 5_000),
            transport: "http", connectionID: String(repeating: "i", count: 5_000), method: "tools/call",
            tool: stacked + String(repeating: "x", count: 5_000), arguments: "{\"a\":\"\u{202E}b\n\u{200B}c\"}",
            decision: .allowed, errorCode: String(repeating: "e", count: 5_000)))
    let record = try #require(try await store.records().first)
    for field in [record.clientName, record.connectionID, record.tool, record.errorCode].compactMap(\.self) {
        #expect(field.utf8.count <= AuditStore.fieldLimit)
    }
    #expect(stored.tool == record.tool)
    // One line: marks capped, invisible and bidi characters gone, at most 64 scalars.
    #expect(record.displayTool.hasPrefix("f\u{0301}\u{0301}\u{0301}ind") && !record.displayTool.contains("\u{202E}"))
    #expect(record.displayTool.unicodeScalars.count <= 64)
    // A block: lines kept, invisible characters shown.
    #expect(record.displayArguments == "{\"a\":\"‹U+202E›b\n‹U+200B›c\"}")
    let untitled = AuditRecord(
        timestamp: Date(), clientName: "c", transport: "http", method: "ping", decision: .allowed)
    #expect(untitled.displayTool == "ping" && untitled.displayArguments == nil)
}
