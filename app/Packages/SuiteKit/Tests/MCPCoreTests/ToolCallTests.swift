import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Testing

@Test("arguments that break the schema become an invalid_argument error result")
func invalidArguments() async throws {
    let harness = try Harness()
    let reply = await harness.request(
        1, "tools/call", stateless(["name": "echo", "arguments": ["count": 11, "extra": true]]))
    let result = try #require(reply.result)
    #expect(result["isError"] == true)
    let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
    #expect(text.hasPrefix("invalid_argument: "))
    #expect(text.contains("`text` is required"))
    #expect(text.contains("`count` must be at most 10"))
    #expect(text.contains("`extra` is not a recognised argument"))
    #expect(harness.observer.all.last?.outcome == .toolError(.invalidArgument))
}

@Test("protocol problems are JSON-RPC errors: missing name, unknown tool, non-object arguments")
func protocolErrors() async throws {
    let harness = try Harness()
    let missing = await harness.request(1, "tools/call", stateless())
    #expect(missing.error?.code == JSONRPCError.invalidParamsCode)
    let unknown = await harness.request(2, "tools/call", stateless(["name": "nope"]))
    #expect(unknown.error?.code == JSONRPCError.invalidParamsCode)
    #expect(unknown.error?.message == "Unknown tool: nope")
    let badArguments = await harness.request(3, "tools/call", stateless(["name": "echo", "arguments": [1]]))
    #expect(badArguments.error?.code == JSONRPCError.invalidParamsCode)
    #expect(harness.observer.all.map(\.outcome) == Array(repeating: .protocolError(-32602), count: 3))
    #expect(harness.observer.all[1].toolName == "nope")
}

@Test("tool failures are isError results with the code first; output-schema tools get structured errors")
func toolFailures() async throws {
    let harness = try Harness()
    let fail = try #require(await harness.request(1, "tools/call", stateless(["name": "fail"])).result)
    #expect(fail["isError"] == true)
    #expect(fail["content"] == [["type": "text", "text": "not_found: No such thing"]])
    #expect(fail["structuredContent"] == nil)

    let typed = try #require(await harness.request(2, "tools/call", stateless(["name": "typed"])).result)
    #expect(typed["structuredContent"] == ["error": ["code": "timeout", "message": "Too slow"]])
    #expect(harness.observer.all.map(\.outcome) == [.toolError(.notFound), .toolError(.timeout)])
}

@Test("progress goes out with the request's token, only increasing, never after the result")
func progressNotifications() async throws {
    let harness = try Harness()
    let emitted = Emitted()
    let reply = await harness.request(
        1, "tools/call", stateless(["name": "progress"], extra: ["progressToken": "tok"]), emitted: emitted)
    #expect(reply.result?["content"] == [["type": "text", "text": "ok"]])
    #expect(
        emitted.all == [
            .notification(
                method: "notifications/progress",
                params: ["progressToken": "tok", "progress": 1.0, "total": 2.0, "message": "half"]),
            .notification(
                method: "notifications/progress", params: ["progressToken": "tok", "progress": 2.0, "total": 2.0]),
        ])

    let silent = Emitted()
    _ = await harness.request(2, "tools/call", stateless(["name": "progress"]), emitted: silent)
    #expect(silent.all.isEmpty)

    let reporter = MCPCore.ProgressReporter(token: 5, emit: silent.emit)
    #expect(reporter.isEnabled && !MCPCore.ProgressReporter.disabled.isEnabled)
    reporter.finish()
    await reporter.report(10)
    #expect(silent.all.isEmpty)
}

/// Records calls and can short-circuit them.
private struct TestInterceptor: ToolCallInterceptor {
    let block: Bool

    func intercept(
        _ call: ToolCall, context: ToolContext, proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult {
        context.annotations[ResourceAnnotationKey.self] = ResourceAnnotation(connectionID: "c1", namespace: "db.coll")
        context.annotations[ItemCountAnnotationKey.self] = 3
        if block { return ToolResult(failure: ToolFailure(.denied, "Blocked by test")) }
        var result = await proceed(call, context)
        result.content.append(.text("intercepted \(context.toolName) for \(context.client?.name ?? "?")"))
        return result
    }
}

@Test("the interceptor wraps valid calls and its annotations reach the record")
func interceptorWrapsCalls() async throws {
    let passing = try Harness(interceptor: TestInterceptor(block: false))
    let result = try #require(
        await passing.request(1, "tools/call", stateless(["name": "echo", "arguments": ["text": "a"]])).result)
    #expect(result["content"]?.arrayValue?.last?["text"] == "intercepted echo for agent")
    let record = try #require(passing.observer.all.last)
    #expect(record.annotations[ResourceAnnotationKey.self]?.namespace == "db.coll")
    #expect(record.annotations[ItemCountAnnotationKey.self] == 3)

    let blocking = try Harness(interceptor: TestInterceptor(block: true))
    let denied = try #require(await blocking.request(1, "tools/call", stateless(["name": "fail"])).result)
    #expect(denied["content"] == [["type": "text", "text": "denied: Blocked by test"]])
    // Invalid arguments never reach the interceptor.
    let invalid = try #require(
        await blocking.request(2, "tools/call", stateless(["name": "echo", "arguments": [:]])).result)
    #expect(invalid["content"]?.arrayValue?.first?["text"]?.stringValue?.hasPrefix("invalid_argument") == true)
}

@Test("a reused in-flight id is rejected; responses and client errors are ignored")
func duplicateIDs() async throws {
    let harness = try Harness()
    async let first = harness.request(1, "tools/call", stateless(["name": "wait"]))
    await harness.clock.waitForSleepers()
    let second = await harness.request(1, "tools/call", stateless(["name": "wait"]))
    #expect(second.error?.message == "Request id is already in use")
    #expect(await harness.server.handle(.response(id: .int(9), result: [:]), connection: Harness.http) == MCPReply())
    let clientError = JSONRPCMessage.error(id: nil, error: JSONRPCError(code: 1, message: "x"))
    #expect(await harness.server.handle(clientError, connection: Harness.http) == MCPReply())
    harness.clock.advance(by: .seconds(3600))
    #expect(await first.result?["isError"] == false)
}

@Test("cancelling the transport's task cancels the tool")
func transportCancellation() async throws {
    let harness = try Harness()
    let task = Task { await harness.request(1, "tools/call", stateless(["name": "wait"])) }
    await harness.clock.waitForSleepers()
    task.cancel()
    #expect(await task.value.message == nil)
    #expect(harness.observer.all.last?.outcome == .cancelled)
}

@Test("a tool that finishes its work despite a cancel is audited as succeeded, with no reply")
func cancelAfterCommit() async throws {
    let harness = try Harness()
    let clock = harness.clock
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "commit", description: "Finishes even when cancelled.")) { _, _ in
            try? await clock.sleep(for: .seconds(3600))
            return .text("committed")
        })
    async let call = harness.request(1, "tools/call", stateless(["name": "commit"]))
    await harness.clock.waitForSleepers()
    await harness.notify("notifications/cancelled", ["requestId": 1])
    #expect(await call.message == nil)
    #expect(harness.observer.all.last?.outcome == .succeeded)
}

@Test("the in-flight registry cancels by scope and id")
func inFlightRegistry() {
    let registry = InFlightRegistry()
    let hits = Emitted()
    #expect(
        registry.begin(scope: "a", id: .int(1)) { Task { await hits.emit(.notification(method: "a1", params: nil)) } })
    #expect(!registry.begin(scope: "a", id: .int(1)) {})
    #expect(registry.begin(scope: "b", id: .int(1)) {})
    #expect(!registry.cancel(scope: "a", id: .int(2)))
    #expect(registry.cancel(scope: "a", id: .int(1)))
    #expect(registry.end(scope: "a", id: .int(1)))
    #expect(!registry.end(scope: "b", id: .int(1)))
    #expect(registry.begin(scope: "c", id: .string("x")) {})
    registry.cancelAll()
    #expect(registry.end(scope: "c", id: .string("x")))
    #expect(registry.count == 0)
}

@Test("results and failures render the MCP shapes")
func resultShapes() {
    let structured = ToolResult.structured(["n": 1])
    #expect(structured.textMirrorsStructuredContent)
    #expect(
        structured.jsonValue == [
            "content": [["type": "text", "text": #"{"n":1}"#]], "structuredContent": ["n": 1], "isError": false,
        ])
    var mirror = structured
    mirror.structuredContent = ["n": 2]
    mirror.refreshTextMirror()
    #expect(mirror.content == [.text(#"{"n":2}"#)])
    var plain = ToolResult.text("hello")
    plain.refreshTextMirror()
    #expect(plain.content == [.text("hello")] && !plain.isError)
    let failure = ToolResult(failure: ToolFailure(.limitExceeded, "Too many", structuredContent: ["x": 1]))
    #expect(failure.isError && failure.errorCode == .limitExceeded && failure.errorMessage == "Too many")
    #expect(failure.structuredContent == ["x": 1])
    let manual = ToolResult(content: [.text("boom")], isError: true, errorCode: "custom")
    #expect(manual.errorMessage == "boom" && manual.errorCode?.description == "custom")
    #expect(ToolFailure(.denied, "no").errorObject == ["error": ["code": "denied", "message": "no"]])
    #expect(
        [ToolErrorCode.appUnavailable, .userRejected, .cancelled, .internalError].map(\.rawValue) == [
            "app_unavailable", "user_rejected", "cancelled", "internal",
        ])
}

@Test("protocol versions order by date and know their era")
func protocolVersions() {
    #expect(ProtocolVersion.june2025 < .november2025 && ProtocolVersion.november2025 < .july2026)
    #expect(ProtocolVersion.july2026.era == .stateless && ProtocolVersion.june2025.era == .legacy)
    #expect(ProtocolVersion(rawValue: "2027-01-01").era == .stateless)
    #expect(ProtocolVersion.july2026.description == "2026-07-28")
    let configuration = ServerConfiguration(
        name: "n", version: "v", supportedVersions: [.june2025, .july2026], listTTL: .milliseconds(1500),
        maxLegacySessions: 0)
    #expect(configuration.supportedVersions == [.july2026, .june2025])
    #expect(configuration.maxLegacySessions == 1)
    #expect(configuration.serverInfo == ["name": "n", "version": "v"])
}

@Test("client info needs a name")
func clientInfo() {
    #expect(ClientInfo(json: ["name": ""]) == nil)
    #expect(ClientInfo(json: nil) == nil)
    #expect(ClientInfo(json: ["name": "x", "title": "X"])?.jsonValue == ["name": "x", "title": "X"])
    #expect(ConnectionContext(transport: "http").cancellationScope == "http:-:-")
    #expect(ConnectionContext(transport: "http", sessionID: "s").cancellationScope == "session:s")
    // Stateless requests: one scope per transport connection, even with the same credential (M7).
    let first = ConnectionContext(transport: "http", credentialID: "t", peerID: "p1")
    let second = ConnectionContext(transport: "http", credentialID: "t", peerID: "p2")
    #expect(first.cancellationScope != second.cancellationScope)
    #expect(
        ConnectionContext(transport: "http", credentialID: "t", sessionID: "s", peerID: "p1").cancellationScope
            == "session:s")
}

@Test("self-reported client names are sanitized before anyone shows them")
func clientNameSanitizing() throws {
    let spoof = try #require(
        ClientInfo(json: [
            "name": "Claude Code to read 1 document (safe)?\n\n\n\u{202E}evil\u{200B}", "version": "1\n2",
        ]))
    #expect(spoof.name == "Claude Code to read 1 document (safe)? evil")
    #expect(spoof.version == "1 2")
    let long = try #require(ClientInfo(json: ["name": .string(String(repeating: "a", count: 200))]))
    #expect(long.name.count == ClientInfo.maxNameLength && long.name.hasSuffix("…"))
    #expect(ClientInfo(json: ["name": "\u{200B}\n"]) == nil)
    #expect(ClientInfo.sanitized("  a \t b  ", limit: 10) == "a b")
}
