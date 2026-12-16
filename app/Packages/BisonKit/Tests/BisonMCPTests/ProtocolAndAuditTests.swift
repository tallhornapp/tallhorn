import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import MCPAudit
import MCPCore
import MCPPolicy
import MCPWire
import SuiteTestSupport
import Testing

@testable import BisonMCP

private func response(_ reply: MCPReply) -> JSONValue? {
    if case .response(_, let result)? = reply.message { return result }
    return nil
}

@Test("legacy era: initialize → tools/list → tools/call", .spec("MCP-12", "MCP-13"))
func legacyTranscript() async throws {
    let fixture = try Fixture()
    let server = fixture.server
    let initialize = await server.handle(
        .request(
            id: .int(1), method: "initialize",
            params: [
                "protocolVersion": "2025-06-18", "capabilities": [:],
                "clientInfo": ["name": "Claude Desktop", "version": "1.0"],
            ]), connection: Fixture.connection)
    let session = try #require(initialize.sessionID)
    let instructions = try #require(response(initialize)?["instructions"]?.stringValue)
    #expect(response(initialize)?["serverInfo"]?["name"] == "tallhorn")
    let head = String(instructions.prefix(512))
    #expect(head.contains("list_connections") && head.contains("`connection`") && head.contains("show_in_app"))

    var context = Fixture.connection
    context.sessionID = session
    _ = await server.handle(.notification(method: "notifications/initialized", params: nil), connection: context)
    let list = await server.handle(.request(id: .int(2), method: "tools/list", params: nil), connection: context)
    let tools = response(list)?["tools"]?.arrayValue ?? []
    #expect(tools.count == 34)
    let names = tools.compactMap { $0["name"]?.stringValue }
    #expect(names == names.sorted())

    let call = await server.handle(
        .request(
            id: .int(3), method: "tools/call",
            params: [
                "name": "count", "arguments": ["connection": "c_read", "database": "shop", "collection": "orders"],
            ]),
        connection: context)
    #expect(response(call)?["structuredContent"]?["count"] == 120)
    #expect(response(call)?["isError"] == false)

    let records = try await fixture.audit()
    #expect(records.map(\.method) == ["initialize", "tools/list", "tools/call"])
    #expect(records.last?.clientName == "Claude Desktop")
    #expect(records.last?.connectionID == "c_read")
    #expect(records.last?.namespace == "shop.orders")
    #expect(records.last?.itemCount == nil)
    #expect(records.last?.decision == .allowed)
}

@Test("stateless era: server/discover → tools/list → tools/call", .spec("MCP-12", "MCP-13"))
func statelessTranscript() async throws {
    let fixture = try Fixture()
    let meta: JSONValue = [
        MCPMeta.protocolVersionKey: "2026-07-28", MCPMeta.clientCapabilitiesKey: [:],
        MCPMeta.clientInfoKey: ["name": "Codex", "version": "0.9"],
    ]
    let discover = await fixture.server.handle(
        .request(id: .int(1), method: "server/discover", params: ["_meta": meta]), connection: Fixture.connection)
    #expect(response(discover)?["instructions"]?.stringValue == BisonMCPServerFactory.instructions)
    let list = await fixture.server.handle(
        .request(id: .int(2), method: "tools/list", params: ["_meta": meta]), connection: Fixture.connection)
    #expect(response(list)?["resultType"] == "complete")
    // What Claude Code checks before it keeps any tool: one value off (cacheScope "global") and it dropped them all.
    for result in [response(discover), response(list)] {
        #expect(result?["cacheScope"] == "private" && result?["ttlMs"] == 300_000)
        #expect(result.map(containsNull) == false)
    }
    let tools = response(list)?["tools"]?.arrayValue ?? []
    #expect(tools.count == 34)
    let annotationKeys: Set<String> = ["title", "readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"]
    for tool in tools {
        let name = tool["name"]?.stringValue ?? "?"
        #expect(tool["inputSchema"]?["type"] == "object", "\(name)")
        let keys = Set(tool["annotations"]?.objectValue.map { Array($0.keys) } ?? [])
        #expect(keys.isSubset(of: annotationKeys), "\(name)")
    }
    let call = await fixture.server.handle(
        .request(
            id: .int(3), method: "tools/call", params: ["name": "list_connections", "arguments": [:], "_meta": meta]),
        connection: Fixture.connection)
    #expect(response(call)?["structuredContent"]?["connections"]?.arrayValue?.count == 6)
    #expect(try await fixture.audit().count == 3)
}

/// `.object` rejects keys it doesn't list (right for arguments). In a result, a client that checks the schema (Claude
/// Code) drops the whole result for one such key: list_dashboards, list_saved_queries and run_saved_query returned
/// nothing to agents. Only the error object is strict, and errors carry exactly its two keys.
@Test("result objects never reject keys they don't declare", .spec("MCP-13"))
func outputSchemasAllowUndeclaredKeys() throws {
    let fixture = try Fixture()
    func strictObjects(_ schema: JSONSchema, path: String) -> [String] {
        var found = schema.additionalProperties == false && path != "error" ? [path.isEmpty ? "(result)" : path] : []
        for (key, child) in schema.properties {
            found += strictObjects(child, path: path.isEmpty ? key : "\(path).\(key)")
        }
        if let items = schema.items { found += strictObjects(items, path: "\(path)[]") }
        return found
    }
    // Keywords the server's own validator doesn't enforce (format, pattern, const) would let a test pass on output a
    // client then rejects.
    func unenforcedKeywords(_ schema: JSONSchema, path: String) -> [String] {
        var found = schema.extra.keys.sorted().map { "\(path.isEmpty ? "(result)" : path).\($0)" }
        for (key, child) in schema.properties {
            found += unenforcedKeywords(child, path: path.isEmpty ? key : "\(path).\(key)")
        }
        if let items = schema.items { found += unenforcedKeywords(items, path: "\(path)[]") }
        return found
    }
    for definition in fixture.server.registry.definitions {
        guard let schema = definition.outputSchema else { continue }
        #expect(strictObjects(schema, path: "").isEmpty, "\(definition.name): \(strictObjects(schema, path: ""))")
        #expect(unenforcedKeywords(schema, path: "").isEmpty, "\(definition.name)")
    }
}

@Test("tools/list: definitions respect client limits and data tools set maxResultSizeChars")
func toolDefinitions() async throws {
    let fixture = try Fixture()
    let definitions = fixture.server.registry.definitions
    let dataTools: Set = ["find", "aggregate", "distinct", "get_more", "get_current_selection", "run_saved_query"]
    for definition in definitions {
        #expect(definition.description.count <= ToolDefinition.maxDescriptionLength)
        #expect(definition.outputSchema != nil, "\(definition.name) has no output schema")
        #expect(definition.inputSchema.additionalProperties == false)
        #expect(definition.name.allSatisfy { $0.isLowercase || $0 == "_" })
        #expect(BisonTools.specs[definition.name] != nil)
        let meta = definition.meta["anthropic/maxResultSizeChars"]
        #expect((meta == .int(200_000)) == dataTools.contains(definition.name), "\(definition.name)")
        if ![
            "list_connections", "list_open_tabs", "focus_tab", "close_tab", "get_current_selection", "get_more",
            "list_saved_queries", "list_dashboards", "open_dashboard", "save_dashboard", "save_dashboard_widget",
            "remove_dashboard_widget", "delete_dashboard",
        ].contains(definition.name) {
            #expect(definition.inputSchema.required.contains("connection"), "\(definition.name)")
        }
    }
    #expect(Set(definitions.map(\.name)) == Set(BisonTools.specs.keys))
}

@Test("unknown keys and wrong types are invalid_argument with structured content", .spec("MCP-40"))
func schemaValidation() async throws {
    let fixture = try Fixture()
    let unknown = await fixture.call("list_databases", ["connection": "c_read", "extra": 1])
    #expect(unknown.code == "invalid_argument")
    #expect(unknown.text.contains("extra"))
    #expect(unknown.structured?["error"]?["code"] == "invalid_argument")
    let missing = await fixture.call("find", ["connection": "c_read", "database": "shop"])
    #expect(missing.code == "invalid_argument")
    let wrongType = await fixture.call(
        "count", ["connection": "c_read", "database": "shop", "collection": "u", "filter": 3])
    #expect(wrongType.code == "invalid_argument")
    let badJSON = await fixture.call(
        "count", ["connection": "c_read", "database": "shop", "collection": "u", "filter": "{bad"])
    #expect(badJSON.code == "invalid_argument")
    #expect(badJSON.structured?["error"] != nil)
}

@Test("exactly one audit record per request, whatever happens", .spec("MCP-40"))
func auditOnce() async throws {
    let presenter = TestPresenter(answer: .deny)
    let fixture = try Fixture(presenter: presenter)
    let server = fixture.server
    var requests = 0
    func send(_ method: String, _ params: JSONValue?) async {
        requests += 1
        _ = await server.handle(
            .request(id: .int(Int64(requests)), method: method, params: params), connection: Fixture.connection)
    }
    await send("initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "x"]])
    await send("tools/list", ["_meta": ["bogus": true]])
    await send("nonexistent/method", nil)
    _ = await server.handle(
        .notification(method: "notifications/cancelled", params: ["requestId": 99]),
        connection: Fixture.connection)
    let calls: [(String, [String: JSONValue])] = [
        ("list_connections", [:]),
        ("find", ["connection": "c_read", "database": "shop", "collection": "users"]),
        ("find", ["connection": "c_show", "database": "shop", "collection": "users"]),
        ("find", ["connection": "c_blocked", "database": "shop", "collection": "users"]),
        ("find", ["connection": "c_read", "database": "shop", "collection": "users", "filter": ["$where": "1"]]),
        ("find", ["connection": "c_read", "nope": true]),
        ("no_such_tool", [:]),
        ("delete_documents", ["connection": "c_rw", "database": "shop", "collection": "users", "filter": ["a": 1]]),
        ("get_more", ["next_cursor": "forged.token"]),
        ("show_query", ["connection": "c_show", "database": "shop", "collection": "orders", "find": [:]]),
    ]
    for (tool, arguments) in calls {
        requests += 1
        _ = await fixture.call(tool, arguments, id: Int64(requests))
    }
    let records = try await fixture.audit()
    #expect(records.count == requests)
    let byTool = Dictionary(grouping: records.filter { $0.tool != nil }, by: { $0.tool ?? "" })
    #expect(byTool["delete_documents"]?.first?.decision == .rejectedByUser)
    #expect(byTool["find"]?.map(\.decision).filter { $0 == .deniedByPolicy }.count == 3)
    #expect(byTool["no_such_tool"]?.first?.errorCode == "jsonrpc-32602")
    #expect(records.allSatisfy { !($0.arguments ?? "").contains("hunter2") })
}

@Test("audit arguments are redacted and resource annotations cover denials", .spec("MCP-40"))
func auditContents() async throws {
    let fixture = try Fixture()
    _ = await fixture.call(
        "find",
        ["connection": "c_show", "database": "shop", "collection": "users", "filter": ["token": "abc-secret-token"]])
    let record = try #require(try await fixture.audit().last)
    #expect(record.decision == .deniedByPolicy)
    #expect(record.connectionID == "c_show")
    #expect(record.namespace == "shop.users")
    #expect(record.arguments?.contains("abc-secret-token") == false)
    #expect(record.clientName == "Claude Code")
    #expect(record.verifiedIdentity == nil)
}

@Test("progress is reported while waiting for approval", .spec("MCP-22"))
func progressWhileWaiting() async throws {
    let presenter = TestPresenter(answer: nil)
    let fixture = try Fixture(presenter: presenter)
    let collected = Locked<[String]>([])
    let meta: JSONValue = [
        MCPMeta.protocolVersionKey: "2026-07-28", MCPMeta.clientCapabilitiesKey: [:],
        MCPMeta.clientInfoKey: ["name": "Zed"], MCPMeta.progressTokenKey: "p1",
    ]
    async let reply = fixture.server.handle(
        .request(
            id: .int(1), method: "tools/call",
            params: [
                "name": "insert_documents", "_meta": meta,
                "arguments": [
                    "connection": "c_rw", "database": "shop", "collection": "users", "documents": [["a": 1]],
                ],
            ]),
        connection: Fixture.connection,
        emit: { message in
            if let text = message.params?["message"]?.stringValue { collected.withLock { $0.append(text) } }
        })
    await presenter.waitForPrompts(1)
    presenter.answerPending(.allowOnce)
    #expect(response(await reply)?["isError"] == false)
    #expect(collected.value == ["Waiting for approval in Tallhorn…"])
}

/// Whether a JSON value holds a null at any depth: an optional member may be left out, never sent as null.
private func containsNull(_ value: JSONValue) -> Bool {
    switch value {
    case .null: true
    case .array(let items): items.contains(where: containsNull)
    case .object(let members): members.values.contains(where: containsNull)
    default: false
    }
}
