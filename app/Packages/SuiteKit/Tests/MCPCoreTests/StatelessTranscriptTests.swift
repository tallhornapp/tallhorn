import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Testing

@Test("stateless transcript: discover → tools/list → tools/call → cancel", .spec("MCP-12"))
func statelessTranscript() async throws {
    let harness = try Harness()
    let discover = try #require(await harness.request(1, "server/discover", stateless()).result)
    #expect(discover["resultType"] == "complete")
    #expect(discover["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"])
    #expect(discover["capabilities"] == ["tools": ["listChanged": true]])
    #expect(discover["_meta"]?[MCPMeta.serverInfoKey]?["name"] == "suite-test")
    #expect(discover["instructions"] == "Use echo.")
    #expect(discover["ttlMs"] == 300_000 && discover["cacheScope"] == "private")

    let list = try #require(await harness.request(2, "tools/list", stateless()).result)
    #expect(list["resultType"] == "complete" && list["ttlMs"] == 300_000 && list["cacheScope"] == "private")
    #expect(list["tools"]?.arrayValue?.count == 5)

    let call = try #require(
        await harness.request(3, "tools/call", stateless(["name": "echo", "arguments": ["text": "yo", "count": 2]]))
            .result)
    #expect(call["resultType"] == "complete")
    #expect(call["structuredContent"] == ["text": "yo", "count": 2])

    async let waiting = harness.request(4, "tools/call", stateless(["name": "wait"]))
    await harness.clock.waitForSleepers()
    #expect(harness.server.inFlight.count == 1)
    await harness.notify("notifications/cancelled", ["requestId": 4])
    #expect(await waiting.message == nil)
    #expect(harness.server.inFlight.count == 0)

    let records = harness.observer.all
    #expect(records.map(\.outcome) == [.succeeded, .succeeded, .succeeded, .cancelled])
    #expect(records[2].client == ClientInfo(name: "agent", version: "2.0"))
    #expect(records[2].protocolVersion == .july2026)
    #expect(harness.server.sessionCount == 0)
}

@Test("stateless requests must name a supported revision and declare capabilities")
func statelessValidation() async throws {
    let harness = try Harness()
    let old = await harness.request(1, "tools/list", ["_meta": statelessMeta(version: "2025-11-25")])
    #expect(old.error?.code == JSONRPCError.unsupportedProtocolVersionCode)
    #expect(old.error?.data?["requested"] == "2025-11-25")
    let bogus = await harness.request(2, "tools/list", ["_meta": [MCPMeta.protocolVersionKey: 20_260_728]])
    #expect(bogus.error?.code == JSONRPCError.unsupportedProtocolVersionCode)
    let noCapabilities = await harness.request(
        3, "tools/list", ["_meta": [MCPMeta.protocolVersionKey: "2026-07-28"]])
    #expect(noCapabilities.error?.code == JSONRPCError.invalidParamsCode)
    let unknown = await harness.request(4, "resources/list", stateless())
    #expect(unknown.error?.code == JSONRPCError.methodNotFoundCode)
    let initialize = await harness.request(5, "initialize", stateless(["protocolVersion": "2025-11-25"]))
    #expect(initialize.error?.code == JSONRPCError.methodNotFoundCode)
    #expect(await harness.request(6, "ping", stateless()).result == ["resultType": "complete"])
    let arrayParams = await harness.request(7, "ping", [1])
    #expect(arrayParams.error?.code == JSONRPCError.invalidParamsCode)
}

@Test("server/discover works without _meta, so clients can learn what we speak")
func bareDiscover() async throws {
    let harness = try Harness()
    let discover = try #require(await harness.request(1, "server/discover").result)
    #expect(discover["resultType"] == "complete")
    let legacyOnly = try Harness(
        configuration: ServerConfiguration(name: "s", version: "1", supportedVersions: [.november2025]))
    #expect(await legacyOnly.request(1, "server/discover").error?.code == JSONRPCError.invalidRequestCode)
    let statelessOnly = try Harness(
        configuration: ServerConfiguration(name: "s", version: "1", supportedVersions: [.july2026]))
    #expect(await statelessOnly.request(1, "ping").error?.code == JSONRPCError.invalidRequestCode)
}

@Test("subscriptions/listen streams list_changed until cancelled")
func listenStreamsNotifications() async throws {
    let harness = try Harness()
    #expect(MCPServer.isStreamingMethod("subscriptions/listen") && !MCPServer.isStreamingMethod("tools/call"))
    let emitted = Emitted()
    let listening = Task { await harness.request(10, "subscriptions/listen", stateless(), emitted: emitted) }
    while harness.server.inFlight.count == 0 { await Task.yield() }
    harness.registry.unregister("fail")
    #expect(!harness.registry.unregister("fail"))
    await emitted.waitFor(count: 1)
    #expect(emitted.all == [.notification(method: "notifications/tools/list_changed", params: nil)])
    await harness.notify("notifications/cancelled", ["requestId": 10])
    #expect(await listening.value.message == nil)
    #expect(harness.observer.all.last?.outcome == .cancelled)
}

@Test("listen ends with a result when the server shuts down; later requests are refused")
func shutdownEndsListeners() async throws {
    let harness = try Harness()
    let listening = Task { await harness.request(10, "subscriptions/listen", stateless()) }
    while harness.server.inFlight.count == 0 { await Task.yield() }
    let duplicate = await harness.request(10, "subscriptions/listen", stateless())
    #expect(duplicate.error?.code == JSONRPCError.invalidRequestCode)
    harness.server.shutdown()
    // Shutdown cancels in-flight work, so the stream ends as cancelled.
    #expect(await listening.value.message == nil)
    let refused = await harness.request(11, "ping", stateless())
    #expect(refused.error?.code == MCPServer.serverStoppedCode)
    #expect(await harness.request(12, "subscriptions/listen", stateless()).error != nil)
}

@Test("a listener whose transport goes away is cancelled")
func listenerTaskCancellation() async throws {
    let harness = try Harness()
    let listening = Task { await harness.request(10, "subscriptions/listen", stateless()) }
    while harness.server.inFlight.count == 0 { await Task.yield() }
    listening.cancel()
    #expect(await listening.value.message == nil)
    #expect(harness.server.inFlight.count == 0)
}

/// Claude Code checks `tools/list` against the protocol's schema and drops every tool when one member is off: Bison sent
/// `cacheScope: "global"`, which isn't one of the two values allowed, and agents got none of its tools.
@Test("list results carry only cache scopes the protocol allows, and no null anywhere", .spec("MCP-12"))
func listResultsMatchTheProtocolSchema() async throws {
    for scope in CacheScope.allCases {
        let harness = try Harness(
            configuration: ServerConfiguration(
                name: "suite-test", version: "1.0", title: "Suite Test", instructions: "Use echo.", cacheScope: scope))
        for (id, method): (Int64, String) in [(1, "server/discover"), (2, "tools/list")] {
            let result = try #require(await harness.request(id, method, stateless()).result)
            #expect(result["cacheScope"]?.stringValue == scope.rawValue, "\(method)")
            #expect(!containsNull(result), "\(method)")
        }
    }
    #expect(CacheScope.allCases.map(\.rawValue) == ["public", "private"])
    #expect(ServerConfiguration(name: "s", version: "1").cacheScope == .private)

    // `ttlMs` must be a whole number of milliseconds, never negative.
    let negative = try Harness(
        configuration: ServerConfiguration(name: "suite-test", version: "1.0", listTTL: .milliseconds(-1)))
    let list = try #require(await negative.request(1, "tools/list", stateless()).result)
    #expect(list["ttlMs"] == 0)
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
