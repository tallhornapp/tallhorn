import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteTestSupport
import Testing

@testable import BisonMCP

/// Every tool × agent level × environment (development, production, production unlocked) ×
/// read-only flag, run through the real server, compared with an independent restatement of
/// SPEC §6.2/§6.4/§6.5/MCP-37.
private enum Environment: CaseIterable {
    case development, production, productionUnlocked
}

private struct Cell: CustomTestStringConvertible, Sendable {
    var tool: String
    var level: AgentLevel
    var environment: Environment
    var readOnly: Bool

    /// UUID-shaped, like real connection ids (saved queries key collection queries by UUID).
    var connectionID: String {
        let levelIndex = AgentLevel.allCases.firstIndex(of: level) ?? 0
        let environmentIndex = Environment.allCases.firstIndex(of: environment) ?? 0
        return String(
            format: "0B150000-7E57-4C1A-B5E0-0000000%02d%02d%d", levelIndex, environmentIndex, readOnly ? 1 : 0)
    }
    var testDescription: String { "\(tool) @ \(level.agentName) \(environment) ro=\(readOnly)" }

    var connection: AgentConnection {
        AgentConnection(
            id: connectionID, name: connectionID, level: level, isProduction: environment != .development,
            isReadOnly: readOnly, allowsProductionWrites: environment == .productionUnlocked)
    }
}

private enum Expected: Equatable {
    case ok
    /// Allowed after the approval panel.
    case confirmed
    case error(String)
}

/// The expected outcome, from the spec rather than from the implementation.
private func expected(_ cell: Cell) -> Expected {
    let effective: AgentLevel =
        cell.environment == .production && cell.level == .readWrite ? .read : cell.level
    switch cell.tool {
    case "list_connections", "list_open_tabs", "get_current_selection", "list_saved_queries", "list_dashboards",
        "save_dashboard":
        return .ok
    case "focus_tab", "close_tab":
        return effective == .blocked ? .error("not_found") : .ok
    case "open_dashboard", "remove_dashboard_widget":
        // DSH-07: every connection the dashboard (or widget) runs on must allow showing data in Bison; nothing is
        // confirmed (production widgets wait for the user inside Bison, and a removal can be undone).
        return effective == .blocked ? .error("denied") : .ok
    case "delete_dashboard":
        return effective == .blocked ? .error("denied") : .confirmed  // deleting always asks
    default:
        break
    }
    guard effective != .blocked else { return .error("not_found") }
    switch cell.tool {
    case "find", "aggregate", "distinct", "get_more", "run_saved_query":
        return effective >= .read ? .ok : .error("denied")
    case "insert_documents", "update_documents", "delete_documents":
        guard effective == .readWrite, !cell.readOnly else { return .error("denied") }
        return .confirmed  // "Always" is the default confirmation setting; production always confirms.
    case "show_query", "show_explain", "open_pipeline_in_builder", "open_query_in_builder", "show_document",
        "save_dashboard_widget":
        return cell.environment == .development ? .ok : .confirmed  // MCP-37: they run a query on the server
    default:
        return .ok  // metadata and navigation: Show in app and above
    }
}

private let tools = [
    "list_connections", "list_databases", "list_collections", "get_schema", "list_indexes", "count", "explain",
    "find", "aggregate", "distinct", "get_more", "insert_documents", "update_documents", "delete_documents",
    "open_connection", "open_collection", "show_query", "show_document", "show_explain",
    "open_pipeline_in_builder", "list_open_tabs", "focus_tab", "close_tab", "get_current_selection",
    "list_saved_queries", "save_query", "run_saved_query", "open_query_in_builder", "list_dashboards",
    "open_dashboard", "save_dashboard", "save_dashboard_widget", "remove_dashboard_widget", "delete_dashboard",
]

private let cells: [Cell] = tools.flatMap { tool in
    AgentLevel.allCases.flatMap { level in
        Environment.allCases.flatMap { environment in
            [false, true].map { Cell(tool: tool, level: level, environment: environment, readOnly: $0) }
        }
    }
}

private func arguments(for cell: Cell, fixture: Fixture, client: String) -> [String: JSONValue] {
    let connection = JSONValue.string(cell.connectionID)
    let namespace: [String: JSONValue] = ["connection": connection, "database": "shop", "collection": "users"]
    switch cell.tool {
    case "list_connections", "list_open_tabs", "get_current_selection", "list_saved_queries", "list_dashboards":
        return [:]
    case "open_dashboard", "delete_dashboard": return ["id": .string("dash_\(cell.connectionID)")]
    case "save_dashboard": return ["title": "Mine"]
    case "save_dashboard_widget":
        return namespace.merging([
            "query": "{}", "type": "table", "title": "Latest", "dashboard": .string("dash_\(cell.connectionID)"),
        ]) { $1 }
    case "remove_dashboard_widget": return ["dashboard": .string("dash_\(cell.connectionID)"), "widget": "w"]
    case "save_query": return namespace.merging(["name": "Mine", "text": "{}"]) { $1 }
    case "run_saved_query":
        return namespace.merging(["id": .string(Fixture.globalQueryID.uuidString)]) { $1 }
    case "open_query_in_builder": return namespace.merging(["text": "{}", "run": true]) { $1 }
    case "list_databases", "open_connection": return ["connection": connection]
    case "list_collections": return ["connection": connection, "database": "shop"]
    case "explain", "show_query", "show_explain": return namespace.merging(["find": [:]]) { $1 }
    case "aggregate", "open_pipeline_in_builder": return namespace.merging(["pipeline": []]) { $1 }
    case "distinct": return namespace.merging(["field": "status"]) { $1 }
    case "insert_documents": return namespace.merging(["documents": [["name": "Dee"]]]) { $1 }
    case "update_documents":
        return namespace.merging(["filter": ["name": "Ann"], "update": ["$set": ["seen": true]]]) { $1 }
    case "delete_documents": return namespace.merging(["filter": ["name": "Nobody"]]) { $1 }
    case "show_document": return namespace.merging(["id": 1]) { $1 }
    case "focus_tab", "close_tab": return ["tab_id": .string("tab_\(cell.connectionID)")]
    case "get_more":
        let sealer = fixture.runtime.engine.sealer
        let token = sealer.seal(
            CursorState(
                find: FindQuery(), namespace: Seed.shop, connection: cell.connectionID, offset: 1, limit: 1,
                principal: CursorSealer.principalHash(Fixture.principalKey(credential: client)),
                expires: sealer.expiry()))
        return ["next_cursor": .string(token)]
    default: return namespace
    }
}

@Test(
    "policy matrix: tool × level × production × read-only", .spec("MCP-01", "MCP-04", "MCP-22", "MCP-37"),
    arguments: tools)
func policyMatrix(tool: String) async throws {
    let toolCells = cells.filter { $0.tool == tool }
    let connections = toolCells.map(\.connection)
    let tabs = toolCells.map {
        AppTab(
            id: "tab_\($0.connectionID)", windowID: "w", connectionID: $0.connectionID, kind: "documents", title: "t")
    }
    let fixture = try Fixture(connections: connections, tabs: tabs)
    fixture.app.setDashboards(
        toolCells.map {
            AppDashboard(
                id: "dash_\($0.connectionID)", title: "Dashboard",
                widgets: [
                    AppDashboard.Widget(
                        DashboardWidget(
                            id: "w", title: "W", kind: .table(TableSpec()),
                            source: DataSource(connection: "a", database: "shop", query: "db.users.find()")),
                        connectionID: $0.connectionID)
                ])
        })
    for (index, cell) in toolCells.enumerated() {
        // A fresh credential per call keeps the denial lockout (MCP-24) out of the matrix; renaming the client
        // wouldn't, since lockouts are keyed by credential.
        let client = "agent-\(index)"
        let prompts = fixture.presenter.presented.count
        let result = await fixture.call(
            tool, arguments(for: cell, fixture: fixture, client: client), client: client, credential: client)
        let prompted = fixture.presenter.presented.count > prompts
        let actual: Expected =
            result.isError ? .error(result.code ?? "?") : (prompted ? .confirmed : .ok)
        #expect(actual == expected(cell), "\(cell.testDescription): \(result.text.prefix(300))")
        #expect(result.structured != nil, "\(cell.testDescription) has no structuredContent")
    }
    // One audit record per call.
    #expect(try await fixture.audit().count == toolCells.count)
}

@Test("list_connections shows exactly the visible connections, without hosts", .spec("MCP-36", "MCP-01"))
func listConnectionsVisibility() async throws {
    let fixture = try Fixture()
    let result = await fixture.call("list_connections")
    let ids = result["connections"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
    #expect(ids == ["c_show", "c_read", "c_rw", "c_prod", "c_prod_rw", "c_ro"])
    let prod = result["connections"]?.arrayValue?.first { $0["id"] == "c_prod" }
    #expect(prod?["level"] == "read")
    #expect(prod?["production"] == true)
    #expect(!result.text.contains("example.com") && !result.text.contains("mongodb://"))
    // Exactly these members: the result schema lets clients accept more, so what's sent is pinned here.
    let keys: Set = ["id", "name", "level", "production", "read_only", "connected"]
    for connection in result["connections"]?.arrayValue ?? [] {
        #expect(Set(connection.objectValue?.keys.map { $0 } ?? []) == keys)
    }
}
