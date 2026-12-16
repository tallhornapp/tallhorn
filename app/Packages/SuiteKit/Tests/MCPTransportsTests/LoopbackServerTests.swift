import Foundation
import MCPCore
import MCPTransports
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

private struct Running {
    let clock = TestClock()
    let mcp: MCPServer
    let http: LoopbackHTTPServer

    init(configuration: LoopbackHTTPServer.Configuration = .init()) async throws {
        mcp = try makeMCPServer(clock: clock)
        http = LoopbackHTTPServer(
            configuration: configuration, server: mcp,
            authenticator: BearerTokenAuthenticator(tokens: ["primary": testToken]), clock: clock)
        try await http.start()
    }

    var port: UInt16 { http.port }

    func post(
        _ body: String, session: String? = nil, token: String = testToken,
        accept: String = "application/json, text/event-stream"
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try #require(http.endpointURL))
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
    }

    func raw(host: String = "127.0.0.1") async throws -> RawClient {
        let client = RawClient(host: host, port: port)
        try await client.connect()
        return client
    }

    func rawRequest(
        _ body: String, host: String? = nil, extraHeaders: String = "", connection: String = "keep-alive"
    ) -> String {
        "POST /mcp HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(port)")\r\nAuthorization: Bearer \(testToken)\r\n"
            + "Content-Type: application/json\r\nConnection: \(connection)\r\n\(extraHeaders)"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }
}

private let stateless =
    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"curl"}}"#

@Test(
    "legacy and stateless clients work end to end over real loopback HTTP", .spec("MCP-12", "MCP-13"),
    .tags(.integration), .integrationOnly)
func endToEnd() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    #expect(running.port > 0)
    #expect(running.http.endpointURL?.absoluteString == "http://127.0.0.1:\(running.port)/mcp")

    let (initData, initResponse) = try await running.post(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"Claude Code"}}}"#
    )
    #expect(initResponse.statusCode == 200)
    let session = try #require(initResponse.value(forHTTPHeaderField: "Mcp-Session-Id"))
    #expect(try JSONValue.parse(initData)["result"]?["protocolVersion"] == "2025-11-25")

    let (listData, _) = try await running.post(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#, session: session)
    #expect(try JSONValue.parse(listData)["result"]?["tools"]?.arrayValue?.count == 3)

    let (callData, callResponse) = try await running.post(
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"},\#(stateless)}}"#
    )
    #expect(callResponse.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let call = try JSONValue.parse(callData)
    #expect(call["result"]?["structuredContent"] == ["text": "hi"])
    #expect(call["result"]?["resultType"] == "complete")

    let (_, wrongToken) = try await running.post(#"{"jsonrpc":"2.0","id":4,"method":"ping"}"#, token: "wrong")
    #expect(wrongToken.statusCode == 401)
}

@Test("progress arrives as server-sent events", .tags(.integration), .integrationOnly)
func sseOverSocket() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    let body =
        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"progress","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"progressToken":1}}}"#
    let (data, response) = try await running.post(body)
    #expect(response.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
    let events = String(decoding: data, as: UTF8.self).components(separatedBy: "\n\n").filter { !$0.isEmpty }
    #expect(events.count == 2)
    #expect(events.first?.contains("notifications/progress") == true)
    #expect(events.last?.contains(#""id":5"#) == true)
}

@Test(
    "forged Host, browser Origin and oversized bodies are rejected on the wire", .spec("MCP-13"),
    .tags(.integration), .integrationOnly)
func wireSecurity() async throws {
    let running = try await Running(configuration: .init(maxBodyBytes: 1024))
    defer { Task { await running.http.stop() } }
    let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#

    let rebinding = try await running.raw()
    try await rebinding.send(running.rawRequest(ping, host: "attacker.example:\(running.port)"))
    #expect(try await rebinding.response().status == 403)
    rebinding.close()

    let browser = try await running.raw()
    try await browser.send(running.rawRequest(ping, extraHeaders: "Origin: https://evil.example\r\n"))
    #expect(try await browser.response().status == 403)
    browser.close()

    let huge = try await running.raw()
    try await huge.send(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\nContent-Length: 4096\r\n\r\n")
    let tooLarge = try await huge.response()
    #expect(tooLarge.status == 413)
    #expect(tooLarge.headers["connection"] == "close")

    // Headers without a token and a body still to come: refused before any body is buffered.
    let unauthenticated = try await running.raw()
    try await unauthenticated.send(
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\nContent-Length: 1000\r\n\r\n{")
    #expect(try await unauthenticated.response().status == 401)
    unauthenticated.close()
    #expect(await huge.closedByServer())

    let garbage = try await running.raw()
    try await garbage.send("NONSENSE\r\n\r\n")
    #expect(try await garbage.response().status == 400)
    #expect(await garbage.closedByServer())
}

@Test(
    "keep-alive serves pipelined requests on one connection; Connection: close ends it",
    .tags(.integration), .integrationOnly)
func keepAliveAndPipelining() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    let client = try await running.raw()
    let first = running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
    let second = running.rawRequest(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#, connection: "close")
    try await client.send(first + second)
    let a = try await client.response()
    let b = try await client.response()
    #expect(a.status == 200 && a.headers["connection"] == "keep-alive" && a.body.contains(#""id":1"#))
    #expect(b.status == 200 && b.body.contains(#""id":2"#))
    #expect(await client.closedByServer())
}

@Test("the server also answers on ::1", .tags(.integration), .integrationOnly)
func ipv6Loopback() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    let client = try await running.raw(host: "::1")
    try await client.send(
        running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, host: "[::1]:\(running.port)"))
    #expect(try await client.response().status == 200)
    client.close()
}

@Test(
    "a client that disconnects cancels its in-flight tool call", .spec("MCP-22"), .tags(.integration), .integrationOnly,
    .timeLimit(.minutes(1)))
func disconnectCancels() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    let client = try await running.raw()
    try await client.send(
        running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wait",\#(stateless)}}"#))
    while running.mcp.inFlight.count == 0 { await Task.yield() }
    client.close()
    while running.mcp.inFlight.count > 0 { await Task.yield() }
    #expect(running.mcp.inFlight.count == 0)
}

@Test(
    "a cancel sent on a second socket stops the request waiting on the first", .spec("MCP-22"),
    .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func cancelOnAnotherSocket() async throws {
    let running = try await Running()
    defer { Task { await running.http.stop() } }
    let caller = try await running.raw()
    try await caller.send(
        running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wait",\#(stateless)}}"#))
    while running.mcp.inFlight.count == 0 { await Task.yield() }
    // The first socket is busy until its request is answered, so the client cancels on another one, naming itself
    // as it did in the request.
    let canceller = try await running.raw()
    try await canceller.send(
        running.rawRequest(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1,\#(stateless)}}"#))
    #expect(try await canceller.response().status == 202)
    // The waiting request ends unanswered (the tool sleeps for an hour otherwise): 202 and no body.
    let answer = try await caller.response()
    #expect(answer.status == 202 && answer.body.isEmpty)
    while running.mcp.inFlight.count > 0 { await Task.yield() }
}

@Test(
    "a connection without a request bearing the token closes after the first-request deadline; others idle longer",
    .spec("MCP-13"), .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func idleTimeout() async throws {
    let running = try await Running(
        configuration: .init(requestTimeout: .seconds(30), firstRequestTimeout: .seconds(5)))
    defer { Task { await running.http.stop() } }
    let anonymous = try await running.raw()
    await running.clock.waitForSleepers()
    running.clock.advance(by: .seconds(5))
    #expect(await anonymous.closedByServer())
    while running.http.connectionCount > 0 { await Task.yield() }

    // After a request with the token, the connection may idle until the request timeout.
    let client = try await running.raw()
    try await client.send(running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    #expect(try await client.response().status == 200)
    await running.clock.waitForSleepers()
    running.clock.advance(by: .seconds(29))
    try await client.send(running.rawRequest(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
    #expect(try await client.response().status == 200)
    await running.clock.waitForSleepers()
    running.clock.advance(by: .seconds(30))
    #expect(await client.closedByServer())
    while running.http.connectionCount > 0 { await Task.yield() }
}

@Test(
    "stop drains idle connections at once and cuts busy ones after the grace period",
    .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func gracefulStop() async throws {
    let running = try await Running(configuration: .init(shutdownGracePeriod: .seconds(5)))
    let idle = try await running.raw()
    try await idle.send(running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    #expect(try await idle.response().status == 200)
    let busy = try await running.raw()
    try await busy.send(
        running.rawRequest(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"wait",\#(stateless)}}"#))
    while running.mcp.inFlight.count == 0 { await Task.yield() }

    let stopped = Flag()
    let stopping = Task {
        await running.http.stop()
        stopped.set()
    }
    #expect(await idle.closedByServer())
    // Only the clock ends the grace period; step it until stop() returns.
    while !stopped.value {
        running.clock.advance(by: .seconds(5))
        await Task.yield()
    }
    await stopping.value
    #expect(await busy.closedByServer())
    #expect(running.http.connectionCount == 0 && running.http.port == 0)
    while running.mcp.inFlight.count > 0 { await Task.yield() }
}

@Test("start fails cleanly when started twice or when the port is taken", .tags(.integration), .integrationOnly)
func startFailures() async throws {
    let running = try await Running()
    await #expect(throws: LoopbackHTTPServer.StartError.alreadyStarted) { try await running.http.start() }
    let squatter = LoopbackHTTPServer(
        configuration: .init(port: running.port), server: running.mcp,
        authenticator: BearerTokenAuthenticator(tokens: [:]))
    await #expect(throws: LoopbackHTTPServer.StartError.addressInUse(address: "127.0.0.1")) {
        try await squatter.start()
    }
    await running.http.stop()
    // A stopped server can start again, on a fresh port.
    try await running.http.start()
    #expect(running.http.port > 0)
    await running.http.stop()
}

@Test(
    "bytes held across connections are capped, and answered requests give theirs back", .spec("MCP-13"),
    .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func inFlightByteBudget() async throws {
    // Room for one maximal request (1 KB body + 1 KB headers), not for two large ones at once.
    let running = try await Running(
        configuration: .init(maxBodyBytes: 1024, maxHeaderBytes: 1024, maxInFlightBytes: 2048))
    defer { Task { await running.http.stop() } }
    let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
    let body = String(repeating: " ", count: 1000 - ping.utf8.count) + ping
    let head =
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\nAuthorization: Bearer \(testToken)\r\n"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
    // A slow client: headers and most of a body, then nothing yet.
    let slow = try await running.raw()
    let start = head + String(body.prefix(900))
    try await slow.send(start)
    while running.http.inFlightBytes < start.utf8.count { await Task.yield() }

    // Another large request would go past what the server holds: it's refused with 503, and its connection closed.
    let crowded = try await running.raw()
    try await crowded.send(head + body)
    #expect(try await crowded.response().status == 503)
    #expect(await crowded.closedByServer())

    // The slow request completes and is answered; its bytes go back.
    try await slow.send(String(body.dropFirst(900)))
    #expect(try await slow.response().status == 200)
    while running.http.inFlightBytes > 0 { await Task.yield() }
    let next = try await running.raw()
    try await next.send(head + body)
    #expect(try await next.response().status == 200)
}

@Test("connections beyond the limit are refused", .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func connectionLimit() async throws {
    let running = try await Running(configuration: .init(maxConnections: 1))
    defer { Task { await running.http.stop() } }
    let first = try await running.raw()
    try await first.send(running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    #expect(try await first.response().status == 200)
    let second = RawClient(port: running.port)
    try? await second.connect()
    #expect(await second.closedByServer())
    try await first.send(running.rawRequest(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
    #expect(try await first.response().status == 200)
}

@Test(
    "at the limit, the oldest connection that never showed the token makes room for a new one", .spec("MCP-13"),
    .tags(.integration), .integrationOnly, .timeLimit(.minutes(1)))
func anonymousConnectionsMakeRoom() async throws {
    let running = try await Running(configuration: .init(maxConnections: 2))
    defer { Task { await running.http.stop() } }
    // One connection that showed the token, and one that sends part of a header section and waits.
    let member = try await running.raw()
    try await member.send(running.rawRequest(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#))
    #expect(try await member.response().status == 200)
    let squatter = try await running.raw()
    try await squatter.send("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\n")
    while running.http.connectionCount < 2 { await Task.yield() }
    // A newcomer gets in and the squatter is closed for it; the member stays.
    let newcomer = try await running.raw()
    try await newcomer.send(running.rawRequest(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
    #expect(try await newcomer.response().status == 200)
    #expect(await squatter.closedByServer())
    try await member.send(running.rawRequest(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#))
    #expect(try await member.response().status == 200)
}

private final class Flag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Bison binds 127.0.0.1 first: when ::1 then failed, the IPv4 socket was cancelled before its dispatch source ever
/// ran, and libdispatch trapped ("Release of an inactive object"), crashing the app at every launch on that port.
@Test(
    "a port held on ::1 alone fails the start cleanly and leaves 127.0.0.1 free", .spec("MCP-13"),
    .tags(.integration), .integrationOnly)
func ipv6SquatterFailsCleanly() async throws {
    let port = UInt16(LocalSockets.unusedPort())
    let squatter = LocalSockets.ipv6Listener(port: port)
    try #require(squatter >= 0)
    defer { close(squatter) }
    let http = LoopbackHTTPServer(
        configuration: .init(port: port), server: try makeMCPServer(clock: TestClock()),
        authenticator: BearerTokenAuthenticator(tokens: [:]))
    await #expect(throws: LoopbackHTTPServer.StartError.addressInUse(address: "::1")) { try await http.start() }
    // The IPv4 socket it had bound is closed at once: the same port binds again.
    let ipv4 = LocalSockets.listener(port: Int(port))
    defer { close(ipv4.fd) }
    #expect(ipv4.port == Int(port))
}

@Test(
    "a stopped server's port is free as soon as stop returns", .spec("MCP-13"), .tags(.integration),
    .integrationOnly)
func portIsFreeAfterStop() async throws {
    let running = try await Running()
    let port = running.port
    await running.http.stop()
    let again = LoopbackHTTPServer(
        configuration: .init(port: port), server: running.mcp, authenticator: BearerTokenAuthenticator(tokens: [:]))
    try await again.start()
    #expect(again.port == port)
    await again.stop()
}
