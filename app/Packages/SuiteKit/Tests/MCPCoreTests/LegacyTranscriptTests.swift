import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Testing

private func initialize(_ harness: Harness, version: String = "2025-11-25") async throws -> String {
    let reply = await harness.request(
        1, "initialize",
        [
            "protocolVersion": .string(version), "capabilities": ["roots": [:]],
            "clientInfo": ["name": "Claude Code", "version": "2.1"],
        ])
    return try #require(reply.sessionID)
}

@Test("legacy transcript: initialize → initialized → tools/list → tools/call → cancel", .spec("MCP-12"))
func legacyTranscript() async throws {
    let harness = try Harness()
    let reply = await harness.request(
        1, "initialize",
        [
            "protocolVersion": "2025-11-25", "capabilities": [:],
            "clientInfo": ["name": "Claude Code", "version": "2.1"],
        ])
    let session = try #require(reply.sessionID)
    let result = try #require(reply.result)
    #expect(result["protocolVersion"] == "2025-11-25")
    #expect(result["capabilities"] == ["tools": ["listChanged": true]])
    #expect(result["capabilities"]?["logging"] == nil)
    #expect(result["serverInfo"] == ["name": "suite-test", "version": "1.0", "title": "Suite Test"])
    #expect(result["instructions"] == "Use echo.")
    #expect(result["resultType"] == nil)
    // The 2026-07-28 cache hints belong to stateless results only.
    #expect(result["cacheScope"] == nil && result["ttlMs"] == nil)

    let connection = ConnectionContext(transport: "http", credentialID: "token-1", sessionID: session)
    #expect(!harness.server.isSessionInitialized(session))
    await harness.notify("notifications/initialized", connection: connection)
    #expect(harness.server.isSessionInitialized(session))

    let list = try #require(await harness.request(2, "tools/list", [:], connection: connection).result)
    let names = list["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
    #expect(names == ["echo", "fail", "progress", "typed", "wait"])
    #expect(list["ttlMs"] == nil && list["resultType"] == nil && list["cacheScope"] == nil)
    let echo = try #require(list["tools"]?.arrayValue?.first)
    #expect(echo["annotations"]?["readOnlyHint"] == true)
    #expect(echo["annotations"]?["title"] == "Echo")
    #expect(echo["_meta"]?["anthropic/maxResultSizeChars"] == 200_000)
    #expect(echo["inputSchema"]?["additionalProperties"] == false)

    let call = try #require(
        await harness.request(3, "tools/call", ["name": "echo", "arguments": ["text": "hi"]], connection: connection)
            .result)
    #expect(call["structuredContent"] == ["text": "hi"])
    #expect(call["content"] == [["type": "text", "text": #"{"text":"hi"}"#]])
    #expect(call["isError"] == false)

    async let waiting = harness.request(4, "tools/call", ["name": "wait"], connection: connection)
    await harness.clock.waitForSleepers()
    await harness.notify("notifications/cancelled", ["requestId": 4, "reason": "user"], connection: connection)
    let cancelled = await waiting
    #expect(cancelled.message == nil)

    let records = harness.observer.all
    #expect(records.map(\.method) == ["initialize", "tools/list", "tools/call", "tools/call"])
    #expect(records.map(\.outcome) == [.succeeded, .succeeded, .succeeded, .cancelled])
    #expect(records[2].client == ClientInfo(name: "Claude Code", version: "2.1"))
    #expect(records[2].protocolVersion == .november2025)
    #expect(records[2].toolName == "echo" && records[2].arguments == ["text": "hi"])
    #expect(records[0].startedAt == Date(timeIntervalSince1970: 1_000))
}

@Test("initialize negotiates: a known legacy version is echoed, anything else gets our newest legacy version")
func negotiation() async throws {
    let harness = try Harness()
    let old = try #require(
        await harness.request(1, "initialize", ["protocolVersion": "2025-06-18"]).result)
    #expect(old["protocolVersion"] == "2025-06-18")
    let future = try #require(
        await harness.request(2, "initialize", ["protocolVersion": "2099-01-01"]).result)
    #expect(future["protocolVersion"] == "2025-11-25")
    let missing = await harness.request(3, "initialize", [:])
    #expect(missing.error?.code == JSONRPCError.invalidParamsCode)

    let statelessOnly = try Harness(
        configuration: ServerConfiguration(name: "s", version: "1", supportedVersions: [.july2026]))
    let refused = await statelessOnly.request(1, "initialize", ["protocolVersion": "2025-11-25"])
    #expect(refused.error?.code == JSONRPCError.unsupportedProtocolVersionCode)
    #expect(refused.error?.data?["supported"] == ["2026-07-28"])
}

@Test("legacy requests need a live session; ping works before initialize")
func sessionRequired() async throws {
    let harness = try Harness()
    #expect(await harness.request(1, "ping").result == [:])
    let noSession = await harness.request(2, "tools/list")
    #expect(noSession.error?.code == JSONRPCError.invalidRequestCode)
    let unknown = await harness.request(
        3, "tools/list", connection: ConnectionContext(transport: "http", sessionID: "nope"))
    #expect(unknown.error?.code == JSONRPCError.invalidRequestCode)

    let session = try await initialize(harness)
    let connection = ConnectionContext(transport: "http", sessionID: session)
    #expect(await harness.request(4, "ping", connection: connection).result == [:])
    for method in ["logging/setLevel", "resources/list", "server/discover", "subscriptions/listen"] {
        #expect(await harness.request(5, method, connection: connection).error?.code == JSONRPCError.methodNotFoundCode)
    }
    harness.server.endSession(session)
    #expect(!harness.server.hasSession(session))
    #expect(await harness.request(6, "tools/list", connection: connection).error != nil)
}

@Test("the least recently used session is dropped beyond the limit")
func sessionEviction() async throws {
    let harness = try Harness(
        configuration: ServerConfiguration(name: "s", version: "1", maxLegacySessions: 2))
    let first = try await initialize(harness)
    let second = try await initialize(harness)
    _ = await harness.request(9, "ping", connection: ConnectionContext(transport: "http", sessionID: first))
    let third = try await initialize(harness)
    #expect(harness.server.sessionCount == 2)
    #expect(harness.server.hasSession(first) && harness.server.hasSession(third))
    #expect(!harness.server.hasSession(second))
}

@Test("registry changes reach legacy sessions as tools/list_changed")
func legacyListChanged() async throws {
    let harness = try Harness()
    let session = try await initialize(harness)
    let stream = try #require(harness.server.notifications(forSession: session))
    #expect(harness.server.notifications(forSession: "missing") == nil)
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "late", description: "Added later.")) { _, _ in .text("") })
    var iterator = stream.makeAsyncIterator()
    #expect(await iterator.next() == .notification(method: "notifications/tools/list_changed", params: nil))
    harness.server.endSession(session)
    #expect(await iterator.next() == nil)
}

@Test("a cancel from another session can't cancel someone else's request")
func cancellationIsScoped() async throws {
    let harness = try Harness()
    let mine = ConnectionContext(transport: "http", sessionID: try await initialize(harness))
    let theirs = ConnectionContext(transport: "http", sessionID: try await initialize(harness))
    async let waiting = harness.request(7, "tools/call", ["name": "wait"], connection: mine)
    await harness.clock.waitForSleepers()
    await harness.notify("notifications/cancelled", ["requestId": 7], connection: theirs)
    await harness.notify("notifications/cancelled", ["reason": "no id"], connection: mine)
    await harness.notify("notifications/progress", ["progressToken": 1, "progress": 1], connection: mine)
    await harness.notify("notifications/initialized", connection: Harness.http)
    #expect(harness.server.inFlight.count == 1)
    harness.clock.advance(by: .seconds(3600))
    #expect(await waiting.result?["content"] == [["type": "text", "text": "done"]])
}
