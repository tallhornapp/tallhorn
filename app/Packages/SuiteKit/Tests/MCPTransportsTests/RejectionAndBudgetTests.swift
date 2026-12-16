import Foundation
import MCPCore
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

@testable import MCPTransports

/// Collects the engine's request records.
private final class Records: RequestObserver {
    private let records = Mutex<[RequestRecord]>([])
    var all: [RequestRecord] { records.withLock { $0 } }
    func requestCompleted(_ record: RequestRecord) async { records.withLock { $0.append(record) } }
}

private let port: UInt16 = 4567
private let meta =
    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

private func makeHandler(clock: TestClock = TestClock()) throws -> (MCPHTTPHandler, Records) {
    let records = Records()
    let registry = ToolRegistry()
    try registry.register(
        ClosureTool(ToolDefinition(name: "wait", description: "Waits for cancellation", annotations: .readOnly)) {
            _, _ throws(ToolFailure) in
            try? await clock.sleep(for: .seconds(3600))
            if Task.isCancelled { throw ToolFailure(.cancelled, "cancelled") }
            return .text("done")
        })
    let server = MCPServer(
        configuration: ServerConfiguration(name: "t", version: "1"), registry: registry, observer: records,
        clock: clock)
    return (
        MCPHTTPHandler(server: server, authenticator: BearerTokenAuthenticator(tokens: ["primary": "tok"])), records
    )
}

private func post(_ body: String, headers: [String: String] = [:]) -> HTTPRequest {
    var all: [String: [String]] = [
        "host": ["127.0.0.1:\(port)"], "authorization": ["Bearer tok"], "content-type": ["application/json"],
        "accept": ["application/json, text/event-stream"],
    ]
    for (name, value) in headers { all[name.lowercased()] = [value] }
    return HTTPRequest(method: "POST", path: "/mcp", headers: all, body: Data(body.utf8))
}

@Test("bodies refused before the engine (bad JSON, contradicting headers, no session) are audited", .spec("MCP-40"))
func transportRejectionsAreRecorded() async throws {
    let (handler, records) = try makeHandler()
    let sink = RecordingSink()
    await handler.respond(to: post("{nope"), port: port, peer: "p1", sink: sink)
    #expect(sink.json?["error"]?["code"] == .int(Int64(JSONRPCError.parseErrorCode)))
    await handler.respond(
        to: post(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"wait",\#(meta)}}"#,
            headers: ["Mcp-Name": "other"]),
        port: port, peer: "p1", sink: RecordingSink())
    await handler.respond(
        to: post(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#, headers: ["Mcp-Session-Id": "gone"]),
        port: port, peer: "p1", sink: RecordingSink())
    await handler.respond(
        to: post(
            #"{"jsonrpc":"2.0","id":4,"method":"subscriptions/listen","params":{\#(meta)}}"#,
            headers: ["accept": "application/json"]),
        port: port, peer: "p1", sink: RecordingSink())

    let outcomes = records.all.map(\.outcome)
    #expect(
        outcomes == [
            .protocolError(JSONRPCError.parseErrorCode), .protocolError(JSONRPCError.headerMismatchCode),
            .protocolError(JSONRPCError.invalidRequestCode), .protocolError(JSONRPCError.invalidRequestCode),
        ])
    #expect(records.all[1].toolName == "wait" && records.all.allSatisfy { $0.connection.peerID == "p1" })
    // An unauthenticated body is refused before anything is read or recorded.
    await handler.respond(to: post("{nope", headers: ["authorization": "Bearer wrong"]), port: port, sink: sink)
    #expect(records.all.count == 4)
}

@Test(
    "a stateless request is cancelled from the other connection its client's cancel comes on", .spec("MCP-22"),
    .timeLimit(.minutes(1)))
func cancelsFromAnotherConnection() async throws {
    let clock = TestClock()
    let (handler, records) = try makeHandler(clock: clock)
    let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wait",\#(meta)}}"#
    let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
    let sink = RecordingSink()
    async let waiting: Void = handler.respond(to: post(call), port: port, peer: "p1", sink: sink)
    await clock.waitForSleepers()
    // A peer without the token is refused before anything is read.
    await handler.respond(
        to: post(cancel, headers: ["authorization": "Bearer wrong"]), port: port, peer: "p3", sink: RecordingSink())
    #expect(handler.server.inFlight.count == 1)
    // The connection that sent the request is busy waiting for its answer: the cancel comes on another one.
    await handler.respond(to: post(cancel), port: port, peer: "p2", sink: RecordingSink())
    await waiting
    #expect(sink.response?.status == .accepted)
    #expect(records.all.last?.outcome == .cancelled)
}

@Test(
    "requests the HTTP layer refuses are audited when their token checks out, never otherwise", .spec("MCP-40"),
    arguments: [
        (["method": "GET"], 405), (["content-type": "text/plain"], 415), (["accept": "text/html"], 406),
        (["host": "evil.example:4567"], 403),
    ] as [([String: String], Int)])
func authenticatedRefusalsAreAudited(overrides: [String: String], status: Int) async throws {
    let (handler, records) = try makeHandler()
    var request = post(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
    for (name, value) in overrides where name != "method" { request.headers[name] = [value] }
    request.method = overrides["method"] ?? "POST"
    let sink = RecordingSink()
    await handler.respond(to: request, port: port, peer: "p1", sink: sink)
    #expect(sink.response?.status.code == status)
    let record = try #require(records.all.first)
    #expect(record.outcome == .transportRefused(status) && record.method == MCPServer.refusedRequestMethod)
    #expect(record.connection.credentialID == "primary" && record.connection.peerID == "p1")
    // The same request without a valid token leaves nothing: anyone on this Mac can send those.
    request.headers["authorization"] = ["Bearer wrong"]
    await handler.respond(to: request, port: port, peer: "p1", sink: RecordingSink())
    #expect(records.all.count == 1)
}

// MARK: - The byte budget, on one connection

/// A connected socket pair: the server's connection reads one end, the test writes the other.
private struct SocketPair {
    let server: Int32
    let client: Int32

    init() throws {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        server = descriptors[0]
        client = descriptors[1]
        var on: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
    }

    /// What the server wrote back that the client hasn't read yet, without waiting for more.
    func written() -> String {
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(client, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            result.append(contentsOf: chunk[..<count])
        }
        return String(decoding: result, as: UTF8.self)
    }

    func closeClient() { Darwin.close(client) }
}

/// A connection on `pair` as `LoopbackHTTPServer` makes them, whose tools sleep on `clock`. Its idle timer sleeps on a
/// clock of its own that never moves.
private func makeConnection(
    _ pair: SocketPair, budget: ByteBudget, clock: TestClock = TestClock(), handler: MCPHTTPHandler? = nil,
    maxBodyBytes: Int = 4096
) throws -> HTTPConnection {
    let handler = try handler ?? makeHandler(clock: clock).0
    let idle = TestClock()
    let parser = HTTPRequestParser(
        maxHeaderBytes: 1024, maxBodyBytes: maxBodyBytes,
        admitsBody: { headers in
            handler.authenticator.authenticate(authorizationHeader: headers["authorization"]?.first) != nil
        })
    return HTTPConnection(
        channel: SocketChannel(descriptor: pair.server, queue: DispatchQueue(label: "budget-test")), handler: handler,
        port: port, parser: parser, requestTimeout: .seconds(3600), budget: budget,
        sleep: { try await idle.sleep(for: $0) })
}

private func head(token: String?, contentLength: Int) -> String {
    "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\n"
        + (token.map { "Authorization: Bearer \($0)\r\n" } ?? "") + "Content-Length: \(contentLength)\r\n\r\n"
}

@Test(
    "closing gives back what a request held at once, and nothing that arrives later is charged", .spec("MCP-13"),
    .timeLimit(.minutes(1)))
func bytesAfterCloseAreFree() async throws {
    let pair = try SocketPair()
    defer { pair.closeClient() }
    let budget = ByteBudget(limit: 1 << 20)
    let connection = try makeConnection(pair, budget: budget)
    let serving = Task { await connection.run() }
    // Half a request whose token checks out: charged as it arrives.
    let start = head(token: "tok", contentLength: 3_000) + String(repeating: " ", count: 1_000)
    pair.send(start)
    while budget.inUse < start.utf8.count { await Task.yield() }
    connection.close()
    #expect(budget.inUse == 0)
    // The rest comes too late: it's dropped, not charged.
    connection.received(Data(count: 2_000))
    await serving.value
    #expect(budget.inUse == 0 && budget.peak == start.utf8.count)
}

@Test("a peer that sends more than one maximal request ahead is cut off", .spec("MCP-13"), .timeLimit(.minutes(1)))
func sendingTooFarAheadCloses() async throws {
    let pair = try SocketPair()
    defer { pair.closeClient() }
    let connection = try makeConnection(pair, budget: ByteBudget(limit: 1 << 20))
    let serving = Task { await connection.run() }
    // Headers of at most 1 KB and a body of at most 4 KB: more than that waiting unread ends the connection before
    // any of it is parsed, so nothing is answered (the parser would have refused it with 431).
    connection.received(Data(count: 1024 + 4096 + 1))
    await serving.value
    #expect(pair.written().isEmpty)
}

@Test(
    "a request with the token that doesn't fit the budget is refused with 503, recorded, and its connection closed",
    .spec("MCP-13", "MCP-40"), .timeLimit(.minutes(1)))
func overBudgetRequestsAreRefused() async throws {
    let clock = TestClock()
    let (handler, records) = try makeHandler(clock: clock)
    let pair = try SocketPair()
    defer { pair.closeClient() }
    let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
    let request = head(token: "tok", contentLength: body.utf8.count) + body
    let budget = ByteBudget(limit: request.utf8.count - 1)
    let connection = try makeConnection(pair, budget: budget, clock: clock, handler: handler)
    pair.send(request)
    await connection.run()
    let reply = pair.written()
    #expect(reply.hasPrefix("HTTP/1.1 503 ") && reply.contains("Connection: close"), "\(reply)")
    #expect(records.all.map(\.outcome) == [.transportRefused(503)])
    #expect(budget.inUse == 0)
}

@Test(
    "a request without the token is answered and its connection closed, whatever follows it", .spec("MCP-13"),
    .timeLimit(.minutes(1)))
func refusalsWithoutTheTokenClose() async throws {
    let pair = try SocketPair()
    defer { pair.closeClient() }
    let connection = try makeConnection(pair, budget: ByteBudget(limit: 1 << 20))
    // Pipelined: two requests without the token, the second asking to close (so a connection that kept going after
    // the first would still end).
    let last =
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nConnection: close\r\n"
        + "Content-Length: 0\r\n\r\n"
    pair.send(head(token: nil, contentLength: 0) + last)
    await connection.run()
    let reply = pair.written()
    #expect(reply.hasPrefix("HTTP/1.1 401 ") && reply.contains("Connection: close"), "\(reply)")
    #expect(reply.components(separatedBy: "HTTP/1.1 ").count == 2, "\(reply)")
}

@Test("only a tool call may send a large body; anything else that does is refused with 413", .spec("MCP-13"))
func largeBodiesOnlyForToolCalls() async throws {
    let (handler, records) = try makeHandler()
    let padding = String(repeating: "x", count: MCPHTTPHandler.maxBodyWithoutPayload)
    let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"pad":"\#(padding)"}}"#
    let refused = RecordingSink()
    await handler.respond(to: post(ping), port: port, peer: "p1", sink: refused)
    #expect(refused.response?.status == .payloadTooLarge)
    #expect(records.all.map(\.outcome) == [.transportRefused(413)])
    // A tool call that large is served (here: an unknown tool's error result).
    let call =
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"nope","arguments":{"pad":"\#(padding)"},\#(meta)}}"#
    let served = RecordingSink()
    await handler.respond(to: post(call), port: port, peer: "p1", sink: served)
    #expect(served.response?.status == .ok)
}

@Test(
    "a peer without the token can't use up the budget; a request with one is charged until its body is decoded",
    .spec("MCP-13"), .timeLimit(.minutes(1)))
func budgetChargesOnlyAuthenticatedRequests() async throws {
    // Without the token: headers and part of a body, which the parser refuses with 401.
    let anonymous = try SocketPair()
    let unauthenticatedBudget = ByteBudget(limit: 1 << 20)
    let refused = try makeConnection(anonymous, budget: unauthenticatedBudget)
    anonymous.send(head(token: nil, contentLength: 3_000) + String(repeating: " ", count: 1_000))
    await refused.run()
    anonymous.closeClient()
    #expect(unauthenticatedBudget.peak == 0)

    // With it: charged as it arrives, then given back as soon as the body is decoded, while the call still waits.
    let clock = TestClock()
    let pair = try SocketPair()
    let budget = ByteBudget(limit: 1 << 20)
    let connection = try makeConnection(pair, budget: budget, clock: clock)
    let serving = Task { await connection.run() }
    let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wait",\#(meta)}}"#
    let start = head(token: "tok", contentLength: body.utf8.count)
    pair.send(start + body.prefix(10))
    while budget.inUse < start.utf8.count + 10 { await Task.yield() }
    pair.send(String(body.dropFirst(10)))
    await clock.waitForSleepers()  // the tool runs: its body was decoded
    #expect(budget.inUse == 0 && budget.peak == start.utf8.count + body.utf8.count)
    connection.close()
    await serving.value
    pair.closeClient()
    #expect(budget.inUse == 0)
}

@Test(
    "a malformed or oversized header section that carries the token is audited", .spec("MCP-40"),
    .timeLimit(.minutes(1)))
func malformedAuthenticatedRequestsAreAudited() async throws {
    let (handler, records) = try makeHandler()
    let heads = [
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer tok\r\nNo colon here\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nAuthorization: Bearer tok\r\nX-Pad: " + String(repeating: "p", count: 2_000)
            + "\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nAuthorization: Bearer wrong\r\nNo colon here\r\n\r\n",
    ]
    for text in heads {
        let pair = try SocketPair()
        let connection = try makeConnection(pair, budget: ByteBudget(limit: 1 << 20), handler: handler)
        connection.received(Data(text.utf8))
        await connection.run()
        pair.closeClient()
    }
    // The third has no valid token: anyone can send that, and it leaves nothing.
    #expect(records.all.map(\.outcome) == [.transportRefused(400), .transportRefused(431)])
}

@Test("a request read just as its connection closes is still recorded, once", .spec("MCP-40"), .timeLimit(.minutes(1)))
func requestsCutOffByCloseAreRecorded() async throws {
    let (handler, records) = try makeHandler()
    let pair = try SocketPair()
    defer { pair.closeClient() }
    let budget = ByteBudget(limit: 1 << 20)
    let connection = try makeConnection(pair, budget: budget, handler: handler)
    let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
    let start = head(token: "tok", contentLength: body.utf8.count) + body.prefix(10)
    // The loop reads the header section and part of the body, and waits for the rest (it's been charged)…
    connection.received(Data(start.utf8))
    let serving = Task { await connection.run() }
    while budget.inUse == 0, !Task.isCancelled { await Task.yield() }
    // …which arrives as the connection closes: whichever comes first, the request leaves one record.
    connection.received(Data(body.dropFirst(10).utf8))
    connection.close()
    await serving.value
    #expect(records.all.count == 1)
}

@Test("an authenticated request refused for its size is audited", .spec("MCP-40"), .timeLimit(.minutes(1)))
func oversizedAuthenticatedRequestsAreAudited() async throws {
    let records = Records()
    let registry = ToolRegistry()
    let server = MCPServer(
        configuration: ServerConfiguration(name: "t", version: "1"), registry: registry, observer: records)
    let handler = MCPHTTPHandler(server: server, authenticator: BearerTokenAuthenticator(tokens: ["primary": "tok"]))
    for token in ["tok", "wrong"] {
        let pair = try SocketPair()
        let connection = try makeConnection(
            pair, budget: ByteBudget(limit: 1 << 20), handler: handler, maxBodyBytes: 100)
        pair.send(head(token: token, contentLength: 5_000))
        await connection.run()
        pair.closeClient()
    }
    // Only the request whose token checked out leaves a record.
    #expect(records.all.map(\.outcome) == [.transportRefused(413)])
    #expect(records.all.first?.connection.credentialID == "primary")
}

@Test("the byte budget admits reservations that fit and frees what's released")
func byteBudget() {
    let budget = ByteBudget(limit: 100)
    #expect(budget.reserve(60) && budget.reserve(40))
    #expect(!budget.reserve(1) && budget.inUse == 100)
    budget.release(30)
    #expect(budget.reserve(30) && !budget.reserve(1))
    budget.release(1_000)
    #expect(budget.inUse == 0)
    #expect(!ByteBudget(limit: -5).reserve(1))
    // The server's budget always fits one maximal request, and bodies are capped well below the old 10 MB.
    let configuration = LoopbackHTTPServer.Configuration(maxBodyBytes: 4_096, maxInFlightBytes: 10)
    #expect(configuration.maxInFlightBytes == 4_096 + configuration.maxHeaderBytes)
    #expect(LoopbackHTTPServer.Configuration().maxBodyBytes <= 2 * 1024 * 1024)
}
