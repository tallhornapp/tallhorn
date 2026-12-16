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

private func request(id: Int64 = 1) -> RequestRecord {
    RequestRecord(
        requestID: .int(id), method: "tools/call", toolName: "find", client: ClientInfo(name: "Claude Code"),
        connection: ConnectionContext(transport: "http", credentialID: "t"), startedAt: Date(timeIntervalSince1970: 100)
    )
}

private final class Counts: Sendable {
    private let values = Mutex<[Int]>([])
    var all: [Int] { values.withLock { $0 } }
    func append(_ value: Int) { values.withLock { $0.append(value) } }
}

@Test("a record the store refuses is counted and reported, never dropped silently", .spec("MCP-40"))
func failedAppendsAreVisible() async throws {
    // No audit table: every append fails.
    let failures = Counts()
    let recorder = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: [])), onFailure: { failures.append($0) })
    await recorder.requestCompleted(request(id: 1))
    await recorder.requestCompleted(request(id: 2))
    #expect(recorder.health.droppedRecords == 2)
    #expect(failures.all == [1, 2])

    // A recorder that stores fine reports nothing.
    let healthy = AuditRecorder(
        store: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        onFailure: { failures.append($0) })
    await healthy.requestCompleted(request())
    #expect(healthy.health.droppedRecords == 0 && failures.all.count == 2)
}

private func record(_ client: String) -> AuditRecord {
    AuditRecord(
        timestamp: Date(timeIntervalSince1970: 1_800_000_000), clientName: client, transport: "http",
        method: "tools/call", tool: "find", decision: .allowed)
}

@Test("the client filter ignores case in every script, not just ASCII", .spec("MCP-41"))
func clientFilterFoldsUnicode() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    for name in ["Éva Agent", "Ωmega", "Claude Code", "Straße Bot"] { try await store.append(record(name)) }
    #expect(try await store.records(matching: AuditQuery(clientName: "éva")).map(\.clientName) == ["Éva Agent"])
    #expect(try await store.records(matching: AuditQuery(clientName: "ωMEGA")).map(\.clientName) == ["Ωmega"])
    #expect(try await store.count(matching: AuditQuery(clientName: "CLAUDE")) == 1)
    #expect(try await store.records(matching: AuditQuery(clientName: "nobody")).isEmpty)
    #expect(AuditStore.clientName("ÉVA", contains: "év"))
}

@Test("the client filter looks names up through the client index")
func clientFilterUsesTheIndex() async throws {
    let database = try AppDatabase.inMemory(migrations: AuditStore.migrations)
    func plan(_ sql: String) async throws -> [String] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: ["a", "b"]).compactMap {
                $0["detail"] as String?
            }
        }
    }
    let names = try await plan("SELECT DISTINCT client_name FROM mcp_audit_event WHERE ? <> ?")
    let rows = try await plan("SELECT * FROM mcp_audit_event WHERE client_name IN (?, ?) ORDER BY ts DESC")
    #expect(names.contains { $0.contains("mcp_audit_event_client") }, "\(names)")
    #expect(rows.contains { $0.contains("mcp_audit_event_client") }, "\(rows)")
}

@Test("a flood of distinct client names is still filtered correctly")
func clientFilterWithManyNames() async throws {
    let store = AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations))
    // More matching names than are looked up through the index: matched row by row instead.
    for index in 0..<600 { try await store.append(record("Agent Ä\(index)")) }
    try await store.append(record("Other"))
    #expect(try await store.count(matching: AuditQuery(clientName: "agent ä")) == 600)
    #expect(try await store.records(matching: AuditQuery(clientName: "AGENT Ä599")).count == 1)
    #expect(try await store.count(matching: AuditQuery(clientName: "other")) == 1)
}

@Test("records draw agent-chosen names safely", .spec("MCP-41", "MCP-21"))
func recordDisplayText() {
    var record = record("Cl\(String(repeating: "\u{0301}", count: 50))aude")
    record.namespace = "shop.\u{202E}sresu"
    #expect(record.displayClientName == "Cl\u{0301}\u{0301}\u{0301}aude")
    #expect(record.displayNamespace == "shop.sresu")
    record.namespace = nil
    #expect(record.displayNamespace == nil)
}
