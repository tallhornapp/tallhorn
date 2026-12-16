import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

// MARK: - Display text (H19)

/// "Claude" with `marks` combining marks after every letter: a name that draws far above and below its line.
private func zalgo(_ text: String, marks: Int) -> String {
    let stack = String(repeating: "\u{0301}\u{0316}", count: marks / 2)
    return text.map { "\($0)\(stack)" }.joined()
}

private func maxMarksPerCharacter(_ text: String) -> Int {
    var longest = 0
    var run = 0
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: run += 1
        default: run = 0
        }
        longest = max(longest, run)
    }
    return longest
}

@Test("a client name stacked with combining marks keeps a few per letter and is capped by scalars", .spec("MCP-21"))
func combiningMarksAreCapped() throws {
    let name = try #require(ClientInfo(json: ["name": .string(zalgo("Claude", marks: 500))]))
    #expect(maxMarksPerCharacter(name.name) <= DisplayText.maxMarksPerCharacter)
    #expect(name.name.unicodeScalars.count <= ClientInfo.maxNameLength)
    #expect(name.name.hasPrefix("C\u{0301}\u{0316}\u{0301}"))
    // The cap counts scalars, so a long name of marks can't pass as a few characters.
    let marksOnly = DisplayText.line(zalgo(String(repeating: "x", count: 60), marks: 10), limit: 64)
    #expect(marksOnly.unicodeScalars.count == 64 && marksOnly.hasSuffix("…"))
}

@Test("real text with combining marks is left alone", .spec("MCP-21"))
func legitimateMarksSurvive() {
    // Decomposed Vietnamese (two marks on one vowel), Thai, Hindi and Tibetan (three) stay as typed.
    for text in ["Vie\u{0323}\u{0302}t Nam", "ที่นี่", "हिन्दी", "\u{0F66}\u{0F90}\u{0FB1}\u{0F7C}", "Café"] {
        #expect(DisplayText.line(text, limit: 64) == text, "\(text)")
    }
}

@Test("an operation block keeps its lines, shows invisible characters and is never shortened", .spec("MCP-21"))
func blocksRevealInvisibles() {
    let operation =
        "db.users.updateOne(\n\t{ name: \"a\u{202E}cba\" },\n\t{ $set: { x: \"\(zalgo("y", marks: 40))\" } })"
    let shown = DisplayText.block(operation)
    #expect(shown.contains("\n\t{ name: \"a‹U+202E›cba\" },\n"))
    #expect(maxMarksPerCharacter(shown) == DisplayText.maxMarksPerCharacter)
    let long = String(repeating: "x", count: 50_000)
    #expect(DisplayText.block(long) == long)
    #expect(DisplayText.block("a\u{0007}b\u{2028}c") == "a‹U+7›b‹U+2028›c")
}

// MARK: - Cancellation scope (M7)

private func connection(_ peer: String, credential: String = "token-1") -> ConnectionContext {
    ConnectionContext(transport: "http", credentialID: credential, peerID: peer)
}

/// A stateless `wait` from `client` (name and version), with request id `id`.
private func wait(_ id: Int64, from client: String, on peer: String, _ harness: Harness) async -> MCPReply {
    var params = stateless(["name": "wait"])
    params = MCPMeta.stamp(params, with: [MCPMeta.clientInfoKey: ["name": .string(client), "version": "1.0"]])
    return await harness.request(id, "tools/call", params, connection: connection(peer))
}

/// A stateless cancel of request `id`, naming the client the way `stateless()` requests do (agent 2.0).
private func cancel(_ id: Int64) -> JSONValue { stateless(["requestId": .int(id)]) }

/// A cancel of request `id` that names `client` (version 1.0), or no client.
private func cancel(_ id: Int64, from client: String?) -> JSONValue {
    guard let client else { return ["requestId": .int(id)] }
    return MCPMeta.stamp(
        ["requestId": .int(id)], with: [MCPMeta.clientInfoKey: ["name": .string(client), "version": "1.0"]])
}

@Test(
    "a stateless client's cancel from another connection stops its request; ids stay per connection",
    .spec("MCP-22"), .timeLimit(.minutes(1)))
func cancelFromAnotherConnection() async throws {
    let harness = try Harness()
    async let waiting = harness.request(7, "tools/call", stateless(["name": "wait"]), connection: connection("p1"))
    await harness.clock.waitForSleepers()
    // Another connection may use the same id: it's unique per connection.
    let echo = await harness.request(
        7, "tools/call", stateless(["name": "echo", "arguments": ["text": "mine"]]), connection: connection("p2"))
    #expect(echo.result?["structuredContent"]?["text"] == "mine")
    // Another credential's cancel finds nothing of this one's.
    await harness.notify("notifications/cancelled", cancel(7), connection: connection("p3", credential: "t2"))
    #expect(harness.server.inFlight.count == 1)
    // HTTP serves one request at a time per connection, so the cancel comes on another one: it still stops the
    // request (MCP-22), which ends unanswered and is audited as cancelled.
    await harness.notify("notifications/cancelled", cancel(7), connection: connection("p3"))
    #expect(await waiting.message == nil)
    #expect(harness.server.inFlight.count == 0)
    #expect(harness.observer.all.last?.outcome == .cancelled)
}

@Test(
    "a cancel from another connection stops only the request of the client it names, and only when it's the one",
    .spec("MCP-22"), .timeLimit(.minutes(1)))
func cancelsMatchTheClient() async throws {
    let harness = try Harness()
    async let cursor = wait(5, from: "Cursor", on: "p1", harness)
    async let claude = wait(5, from: "Claude Code", on: "p2", harness)
    await harness.clock.waitForSleepers(count: 2)
    // Without a name the cancel can't tell whose it is: neither is cancelled.
    await harness.notify("notifications/cancelled", cancel(5, from: nil), connection: connection("p3"))
    #expect(harness.server.inFlight.count == 2)
    // Named, it stops that client's request only.
    await harness.notify("notifications/cancelled", cancel(5, from: "Claude Code"), connection: connection("p3"))
    #expect(await claude.message == nil)
    #expect(harness.server.inFlight.count == 1)
    // A late cancel for Claude Code's finished request, or a nameless one, never reaches Cursor's, even though it's
    // now the only request with that id.
    await harness.notify("notifications/cancelled", cancel(5, from: "Claude Code"), connection: connection("p4"))
    await harness.notify("notifications/cancelled", cancel(5, from: nil), connection: connection("p4"))
    #expect(harness.server.inFlight.count == 1)
    await harness.notify("notifications/cancelled", cancel(5, from: "Cursor"), connection: connection("p4"))
    #expect(await cursor.message == nil)
    #expect(harness.server.inFlight.count == 0)
}

/// Holds a call (as a confirmation prompt would) until `gate` advances, then lets it through even when cancelled.
private struct HoldingInterceptor: ToolCallInterceptor {
    let gate: TestClock

    func intercept(
        _ call: ToolCall, context: ToolContext, proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult {
        try? await gate.sleep(for: .seconds(10))
        return await proceed(call, context)
    }
}

@Test(
    "a cancel from another connection stops a write before it starts, never once it's changing data",
    .spec("MCP-22", "MCP-40"), .timeLimit(.minutes(1)))
func crossConnectionCancelsSpareStartedWrites() async throws {
    let gate = TestClock()
    let harness = try Harness(interceptor: HoldingInterceptor(gate: gate))
    let clock = harness.clock
    let writes = Mutex(0)
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "write", description: "Writes slowly.")) { _, _ in
            writes.withLock { $0 += 1 }
            try? await clock.sleep(for: .seconds(60))
            return .text("written")
        })
    // Cancelled while it waits (for approval): it never starts.
    async let first = harness.request(1, "tools/call", stateless(["name": "write"]), connection: connection("p1"))
    await gate.waitForSleepers()
    await harness.notify("notifications/cancelled", cancel(1), connection: connection("p2"))
    #expect(await first.message == nil)
    #expect(writes.withLock { $0 } == 0)
    #expect(harness.observer.all.last?.outcome == .cancelled)

    // Nor does one whose client went away while it waited (the transport cancels its task).
    let abandoned = Task {
        await harness.request(3, "tools/call", stateless(["name": "write"]), connection: connection("p1"))
    }
    await gate.waitForSleepers()
    abandoned.cancel()
    #expect(await abandoned.value.message == nil)
    #expect(writes.withLock { $0 } == 0)

    // Once it's writing, a cancel from another connection leaves it to finish, answered and audited as done.
    async let second = harness.request(2, "tools/call", stateless(["name": "write"]), connection: connection("p1"))
    await gate.waitForSleepers()
    gate.advance(by: .seconds(10))
    await clock.waitForSleepers()
    await harness.notify("notifications/cancelled", cancel(2), connection: connection("p2"))
    #expect(harness.server.inFlight.count == 1)
    clock.advance(by: .seconds(60))
    #expect(await second.result?["content"]?.arrayValue?.first?["text"] == "written")
    #expect(writes.withLock { $0 } == 1)
    let record = try #require(harness.observer.all.last)
    #expect(record.outcome == .succeeded && record.annotations[ChangeStartedKey.self] == true)
}

@Test("a call whose client is already gone is recorded as cancelled and never runs", .spec("MCP-22", "MCP-40"))
func preCancelledCallsNeverRun() async throws {
    let harness = try Harness()
    let writes = Mutex(0)
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "write", description: "Writes.")) { _, _ in
            writes.withLock { $0 += 1 }
            return .text("written")
        })
    // The transport cancels the task serving a request whose connection closed as it was read.
    let call = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await harness.request(1, "tools/call", stateless(["name": "write"]), connection: connection("p1"))
    }
    #expect(await call.value.message == nil)
    #expect(writes.withLock { $0 } == 0 && harness.server.inFlight.count == 0)
    #expect(harness.observer.all.last?.outcome == .cancelled)
}

@Test("a stateless cancel never reaches a session's request", .spec("MCP-22"), .timeLimit(.minutes(1)))
func statelessCancelsSkipSessions() async throws {
    let harness = try Harness()
    let initialize = await harness.request(
        1, "initialize", ["protocolVersion": "2025-11-25", "clientInfo": ["name": "VS Code"]])
    #expect(initialize.sessionID != nil)
    let session = ConnectionContext(transport: "http", credentialID: "token-1", sessionID: initialize.sessionID)
    async let waiting = harness.request(4, "tools/call", ["name": "wait"], connection: session)
    await harness.clock.waitForSleepers()
    await harness.notify("notifications/cancelled", ["requestId": 4], connection: connection("p9"))
    #expect(harness.server.inFlight.count == 1)
    await harness.notify("notifications/cancelled", ["requestId": 4], connection: session)
    #expect(await waiting.message == nil)
}

@Test(
    "the in-flight registry matches a cancel from another connection by credential and client, one request at most",
    .spec("MCP-22"))
func inFlightSenders() {
    let registry = InFlightRegistry()
    let hits = Mutex<[String]>([])
    func begin(_ scope: String, _ id: Int64, credential: String?, client: String?) {
        let sender = credential.map { InFlightRegistry.Sender(credential: $0, client: client) }
        #expect(registry.begin(scope: scope, id: .int(id), sender: sender) { hits.withLock { $0.append(scope) } })
    }
    func from(_ client: String?, credential: String = "http:t:-") -> InFlightRegistry.Sender {
        InFlightRegistry.Sender(credential: credential, client: client)
    }
    begin("a", 1, credential: "http:t:-", client: "A|1")
    begin("b", 1, credential: "http:t:-", client: "B|1")
    begin("c", 2, credential: "http:t:-", client: nil)
    begin("s", 3, credential: nil, client: nil)
    begin("d1", 4, credential: "http:t:-", client: "D|1")
    begin("d2", 4, credential: "http:t:-", client: "D|1")
    begin("e", 5, credential: "http:t:-", client: "E|1")
    #expect(!registry.cancel(id: .int(1), sentBy: from(nil)))
    #expect(registry.cancel(id: .int(1), sentBy: from("B|1")))
    #expect(!registry.cancel(id: .int(1), sentBy: from("A|1", credential: "http:x:-")))
    // A client name with no request of that id, or none where the request has one, reaches nothing.
    #expect(!registry.cancel(id: .int(2), sentBy: from("Z|9")))
    #expect(!registry.cancel(id: .int(1), sentBy: from("Z|9")))
    #expect(registry.cancel(id: .int(2), sentBy: from(nil)))
    // Two requests from the same client name and version can't be told apart: neither is cancelled.
    #expect(!registry.cancel(id: .int(4), sentBy: from("D|1")))
    // A request registered without a sender (a session's) is never matched this way.
    #expect(!registry.cancel(id: .int(3), sentBy: from(nil)))
    // Once a request starts changing something, only its own scope can stop it.
    #expect(registry.startChange(scope: "e", id: .int(5)))
    #expect(!registry.cancel(id: .int(5), sentBy: from("E|1")))
    #expect(registry.cancel(scope: "e", id: .int(5)))
    // A request cancelled before it starts changing anything must not start.
    #expect(registry.cancel(scope: "a", id: .int(1)) && !registry.startChange(scope: "a", id: .int(1)))
    #expect(registry.startChange(scope: "unknown", id: .int(9)))
    #expect(hits.withLock { $0 } == ["b", "c", "e", "a"])
    #expect(registry.end(scope: "b", id: .int(1)) && registry.end(scope: "a", id: .int(1)))
    #expect(!registry.end(scope: "d1", id: .int(4)))
    #expect(
        ConnectionContext(transport: "http", credentialID: "t", verifiedIdentity: "v", peerID: "p").credentialScope
            == "http:t:v")
}
// MARK: - Rejected messages (M8)

@Test("messages a transport refuses still leave one record each", .spec("MCP-40"))
func rejectedMessagesAreRecorded() async throws {
    let harness = try Harness()
    let connection = ConnectionContext(transport: "http", credentialID: "token-1", peerID: "p1")
    await harness.server.recordRejected(
        nil, error: JSONRPCError(code: JSONRPCError.parseErrorCode, message: "Parse error"), connection: connection)
    let call = JSONRPCMessage.request(
        id: .int(9), method: "tools/call",
        params: stateless(["name": "echo", "arguments": ["text": "x"]]))
    await harness.server.recordRejected(
        call, error: JSONRPCError(code: JSONRPCError.headerMismatchCode, message: "mismatch"), connection: connection)
    // Notifications and responses get no response, and none of them is recorded when it's handled either.
    await harness.server.recordRejected(
        .notification(method: "notifications/cancelled", params: nil),
        error: JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "no session"), connection: connection)
    await harness.server.recordRejected(
        .response(id: .int(10), result: [:]),
        error: JSONRPCError(code: JSONRPCError.invalidRequestCode, message: "no session"), connection: connection)

    let records = harness.observer.all
    #expect(records.count == 2)
    #expect(records[0].method == MCPServer.invalidMessageMethod)
    #expect(records[0].outcome == .protocolError(JSONRPCError.parseErrorCode))
    #expect(records[1].requestID == .int(9) && records[1].toolName == "echo")
    #expect(records[1].arguments == ["text": "x"] && records[1].client?.name == "agent")
    #expect(records[1].outcome == .protocolError(JSONRPCError.headerMismatchCode))
    #expect(records[1].connection.peerID == "p1")
}

// MARK: - Call annotations (M4)

private struct StampingInterceptor: ToolCallInterceptor {
    func intercept(
        _ call: ToolCall, context: ToolContext, proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult {
        call.annotations[ItemCountAnnotationKey.self] = 42
        return await proceed(call, context)
    }
}

@Test("what a policy notes on a call reaches that call's tool, and only that call's", .spec("MCP-25"))
func callAnnotationsTravelWithTheCall() async throws {
    let harness = try Harness(interceptor: StampingInterceptor())
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "noted", description: "Reports its note.")) { _, context in
            .text("\(context.annotations[ItemCountAnnotationKey.self] ?? -1)")
        })
    let result = try #require(await harness.request(1, "tools/call", stateless(["name": "noted"])).result)
    #expect(result["content"]?.arrayValue?.first?["text"] == "42")
    #expect(
        ToolCall(definition: ToolDefinition(name: "t", description: "d"), arguments: [:]).annotations
            !== ToolCall(definition: ToolDefinition(name: "t", description: "d"), arguments: [:]).annotations)
}

// MARK: - What records keep of peers' names (agent text in the Activity views)

@Test("records keep at most a bounded tool or method name, whatever a peer sends", .spec("MCP-40"))
func recordedNamesAreBounded() async throws {
    let harness = try Harness()
    let huge = String(repeating: "x", count: 100_000)
    let unknown = await harness.request(1, "tools/call", stateless(["name": .string(huge)]))
    #expect(unknown.error?.code == JSONRPCError.invalidParamsCode)
    #expect((unknown.error?.message.unicodeScalars.count ?? .max) < 200)
    let unknownMethod = await harness.request(2, huge, stateless())
    #expect(unknownMethod.error?.code == JSONRPCError.methodNotFoundCode)
    #expect((unknownMethod.error?.message.unicodeScalars.count ?? .max) < 200)
    await harness.server.recordRejected(
        .request(id: .int(3), method: huge, params: nil),
        error: JSONRPCError(code: JSONRPCError.headerMismatchCode, message: "mismatch"), connection: Harness.http)
    let records = harness.observer.all
    #expect(records.count == 3)
    #expect(records[0].toolName?.unicodeScalars.count == RequestRecord.maxNameLength)
    #expect(records[0].toolName?.hasSuffix("…") == true)
    #expect(records.dropFirst().allSatisfy { $0.method.unicodeScalars.count == RequestRecord.maxNameLength })
    #expect(RequestRecord.recordable("find") == "find")
}

@Test("a cut block is marked and stays within its limit; without one it's never cut", .spec("MCP-41"))
func cutBlocks() {
    let text = "a\u{202E}" + String(repeating: "b", count: 20)
    #expect(DisplayText.block(text, limit: 5) == "a…")  // a marker is shown whole or not at all
    #expect(DisplayText.block("a\u{202E}bbb", limit: 9) == "a…")  // …even one that filled the limit exactly
    #expect(DisplayText.block(text, limit: 12).unicodeScalars.count == 12)
    #expect(DisplayText.block("abc", limit: 3) == "abc")
    #expect(DisplayText.block("abcd", limit: 3) == "ab…")
    #expect(DisplayText.block(text) == "a‹U+202E›" + String(repeating: "b", count: 20))
}

@Test("a tool that may change something is marked once it starts; a read-only one isn't", .spec("MCP-40"))
func changeStartedIsMarked() async throws {
    let harness = try Harness()
    try harness.registry.register(
        ClosureTool(ToolDefinition(name: "write", description: "Writes.", annotations: ToolAnnotations())) { _, _ in
            .text("ok")
        })
    _ = await harness.request(1, "tools/call", stateless(["name": "write"]))
    _ = await harness.request(2, "tools/call", stateless(["name": "echo", "arguments": ["text": "x"]]))
    let records = harness.observer.all
    #expect(records[0].annotations[ChangeStartedKey.self] == true)
    #expect(records[1].annotations[ChangeStartedKey.self] == nil)
}

@Test("a request the transport refused leaves a record with its status", .spec("MCP-40"))
func refusedRequestsAreRecorded() async throws {
    let harness = try Harness()
    await harness.server.recordRefused(status: 413, connection: connection("p1"))
    let record = try #require(harness.observer.all.first)
    #expect(record.method == MCPServer.refusedRequestMethod && record.outcome == .transportRefused(413))
    #expect(record.connection.credentialID == "token-1" && record.connection.peerID == "p1")
}
