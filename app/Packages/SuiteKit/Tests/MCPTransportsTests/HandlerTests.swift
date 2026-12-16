import Foundation
import MCPCore
import MCPTransports
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

/// Captures what the handler writes.
final class RecordingSink: HTTPResponseSink {
    enum Event: Equatable {
        case response(HTTPResponse)
        case streamHead(HTTPResponse)
        case chunk(String)
    }

    private let recorded = Mutex<[Event]>([])
    var events: [Event] { recorded.withLock { $0 } }

    var response: HTTPResponse? {
        if case .response(let response) = events.first { return response }
        return nil
    }

    var json: JSONValue? { response.flatMap { try? JSONValue.parse($0.body) } }

    func send(_ response: HTTPResponse) async -> Bool {
        recorded.withLock { $0.append(.response(response)) }
        return true
    }

    func startStream(_ head: HTTPResponse) async -> Bool {
        recorded.withLock { $0.append(.streamHead(head)) }
        return true
    }

    func sendChunk(_ data: Data) async -> Bool {
        recorded.withLock { $0.append(.chunk(String(decoding: data, as: UTF8.self))) }
        return true
    }
}

let testToken = "s3cret-token"

func makeMCPServer(clock: TestClock = TestClock()) throws -> MCPServer {
    let registry = ToolRegistry()
    try registry.register([
        ClosureTool(ToolDefinition(name: "echo", description: "Echo", inputSchema: .object(["text": .string()]))) {
            arguments, _ in .structured(.object(arguments))
        },
        ClosureTool(ToolDefinition(name: "progress", description: "Progress")) { _, context in
            await context.progress.report(1, total: 2, message: "half")
            return .text("done")
        },
        ClosureTool(ToolDefinition(name: "wait", description: "Waits for cancellation", annotations: .readOnly)) {
            _, _ in
            try? await clock.sleep(for: .seconds(3600))
            return .text("done")
        },
    ])
    return MCPServer(configuration: ServerConfiguration(name: "t", version: "1"), registry: registry, clock: clock)
}

private struct HandlerFixture {
    let handler: MCPHTTPHandler
    let port: UInt16 = 4567

    init() throws {
        handler = MCPHTTPHandler(
            server: try makeMCPServer(), authenticator: BearerTokenAuthenticator(tokens: ["primary": testToken]))
    }

    func request(
        _ body: String, method: String = "POST", path: String = "/mcp", headers: [String: String] = [:],
        omit: Set<String> = []
    ) -> HTTPRequest {
        var all: [String: [String]] = [
            "host": ["127.0.0.1:\(port)"], "authorization": ["Bearer \(testToken)"],
            "content-type": ["application/json"], "accept": ["application/json, text/event-stream"],
        ]
        for (name, value) in headers { all[name.lowercased()] = [value] }
        for name in omit { all[name] = nil }
        return HTTPRequest(method: method, path: path, headers: all, body: Data(body.utf8))
    }

    func send(_ request: HTTPRequest) async -> RecordingSink {
        let sink = RecordingSink()
        await handler.respond(to: request, port: port, sink: sink)
        return sink
    }
}

private let statelessMeta =
    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

@Test(
    "requests failing the transport checks are refused before the engine sees them", .spec("MCP-13"),
    arguments: [
        ("wrong path", ["path": "/other"], 404),
        ("remote Host (DNS rebinding)", ["host": "evil.example:4567"], 403),
        ("wrong port in Host", ["host": "localhost:80"], 403),
        ("missing Host", ["-host": ""], 403),
        ("browser Origin", ["origin": "https://evil.example"], 403),
        ("null Origin", ["origin": "null"], 403),
        ("missing token", ["-authorization": ""], 401),
        ("wrong token", ["authorization": "Bearer nope"], 401),
        ("wrong scheme", ["authorization": "Basic \(testToken)"], 401),
        ("GET", ["method": "GET"], 405),
        ("DELETE", ["method": "DELETE"], 405),
        ("form body", ["content-type": "application/x-www-form-urlencoded"], 415),
        ("HTML only", ["accept": "text/html"], 406),
    ] as [(String, [String: String], Int)])
func transportChecks(name: String, overrides: [String: String], status: Int) async throws {
    let fixture = try HandlerFixture()
    var headers: [String: String] = [:]
    var omit: Set<String> = []
    for (key, value) in overrides where !["path", "method"].contains(key) {
        if key.hasPrefix("-") { omit.insert(String(key.dropFirst())) } else { headers[key] = value }
    }
    let request = fixture.request(
        #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, method: overrides["method"] ?? "POST",
        path: overrides["path"] ?? "/mcp", headers: headers, omit: omit)
    let sink = await fixture.send(request)
    #expect(sink.response?.status.code == status, "\(name)")
    if status == 401 { #expect(sink.response?.value(of: "WWW-Authenticate") == "Bearer") }
    if status == 405 { #expect(sink.response?.value(of: "Allow") == "POST") }
    #expect(sink.response?.value(of: "Access-Control-Allow-Origin") == nil)
}

@Test("loopback origins, IPv6 hosts and */* accept pass the checks")
func allowedVariants() async throws {
    let fixture = try HandlerFixture()
    for headers in [
        ["origin": "http://localhost:4567", "host": "localhost:4567"],
        ["origin": "https://127.0.0.1:4567", "host": "[::1]:4567", "accept": "*/*"],
        ["content-type": "application/json; charset=utf-8"],
    ] {
        let sink = await fixture.send(fixture.request(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, headers: headers))
        #expect(sink.response?.status == .ok, "\(headers)")
    }
    // A page on another local port is another origin (L3).
    let otherPort = await fixture.send(
        fixture.request(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, headers: ["origin": "http://localhost:3000"]))
    #expect(otherPort.response?.status == .forbidden)
    let noAccept = await fixture.send(
        fixture.request(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, omit: ["accept"]))
    #expect(noAccept.response?.status == .ok)
    let twoOrigins = fixture.request(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
    var request = twoOrigins
    request.headers["origin"] = ["http://localhost", "https://evil.example"]
    #expect(await fixture.send(request).response?.status == .forbidden)
}

@Test("the legacy era runs in a session named by Mcp-Session-Id", .spec("MCP-12", "MCP-13"))
func legacySessionOverHTTP() async throws {
    let fixture = try HandlerFixture()
    let initialize = await fixture.send(
        fixture.request(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"VS Code"}}}"#
        ))
    let session = try #require(initialize.response?.value(of: "Mcp-Session-Id"))
    #expect(initialize.json?["result"]?["protocolVersion"] == "2025-06-18")

    let initialized = await fixture.send(
        fixture.request(
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, headers: ["mcp-session-id": session]))
    #expect(initialized.response?.status == .accepted && initialized.response?.body.isEmpty == true)

    let list = await fixture.send(
        fixture.request(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            headers: ["mcp-session-id": session, "mcp-protocol-version": "2025-06-18"]))
    #expect(list.json?["result"]?["tools"]?.arrayValue?.count == 3)

    let missing = await fixture.send(fixture.request(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#))
    #expect(missing.response?.status == .badRequest)
    let unknown = await fixture.send(
        fixture.request(#"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#, headers: ["mcp-session-id": "gone"]))
    #expect(unknown.response?.status == .notFound)
    let ping = await fixture.send(fixture.request(#"{"jsonrpc":"2.0","id":5,"method":"ping"}"#))
    #expect(ping.json?["result"] == [:])
}

@Test("headers that contradict the body are rejected with -32020")
func headerMismatch() async throws {
    let fixture = try HandlerFixture()
    let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo",\#(statelessMeta)}}"#
    for headers in [
        ["mcp-protocol-version": "2025-11-25"], ["mcp-method": "tools/list"], ["mcp-name": "other"],
    ] {
        let sink = await fixture.send(fixture.request(body, headers: headers))
        #expect(sink.response?.status == .badRequest)
        #expect(sink.json?["error"]?["code"] == -32020, "\(headers)")
        #expect(sink.json?["id"] == 1)
    }
    let legacyBadVersion = await fixture.send(
        fixture.request(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, headers: ["mcp-protocol-version": "1999-01-01"]))
    #expect(legacyBadVersion.json?["error"]?["code"] == -32020)
    let matching = await fixture.send(
        fixture.request(
            body,
            headers: ["mcp-protocol-version": "2026-07-28", "mcp-method": "tools/call", "mcp-name": "echo"]))
    #expect(matching.json?["result"]?["resultType"] == "complete")
}

@Test("bad JSON is a 400 with a JSON-RPC parse error")
func badJSON() async throws {
    let fixture = try HandlerFixture()
    let sink = await fixture.send(fixture.request("{not json"))
    #expect(sink.response?.status == .badRequest)
    #expect(sink.json?["error"]?["code"] == -32700)
    let batch = await fixture.send(fixture.request("[]"))
    #expect(batch.json?["error"]?["code"] == -32600)
}

@Test("progress switches the response to SSE when the client accepts it")
func progressStreamsAsSSE() async throws {
    let fixture = try HandlerFixture()
    let body =
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"progress","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"progressToken":"p"}}}"#
    let streamed = await fixture.send(fixture.request(body))
    guard case .streamHead(let head) = streamed.events.first else {
        Issue.record("expected an SSE head, got \(streamed.events)")
        return
    }
    #expect(head.value(of: "Content-Type") == "text/event-stream")
    #expect(streamed.events.count == 3)
    if case .chunk(let progress) = streamed.events[1] {
        #expect(progress.hasPrefix("event: message\ndata: {") && progress.hasSuffix("}\n\n"))
        #expect(progress.contains("notifications/progress"))
    }
    if case .chunk(let result) = streamed.events[2] { #expect(result.contains(#""id":7"#)) }

    let jsonOnly = await fixture.send(fixture.request(body, headers: ["accept": "application/json"]))
    #expect(jsonOnly.events.count == 1)
    #expect(jsonOnly.json?["result"]?["content"]?.arrayValue?.first?["text"] == "done")
}

@Test("subscriptions/listen needs SSE and opens the stream immediately")
func listenOverHTTP() async throws {
    let fixture = try HandlerFixture()
    let body = #"{"jsonrpc":"2.0","id":9,"method":"subscriptions/listen","params":{\#(statelessMeta)}}"#
    let refused = await fixture.send(fixture.request(body, headers: ["accept": "application/json"]))
    #expect(refused.response?.status == .notAcceptable)

    let sink = RecordingSink()
    let listening = Task { await fixture.handler.respond(to: fixture.request(body), port: fixture.port, sink: sink) }
    while sink.events.isEmpty { await Task.yield() }
    guard case .streamHead = sink.events.first else {
        Issue.record("expected a stream head")
        return
    }
    while fixture.handler.server.inFlight.count == 0 { await Task.yield() }
    fixture.handler.server.sendToolListChanged()
    while sink.events.count < 2 { await Task.yield() }
    #expect(
        sink.events.last
            == .chunk(#"event: message\#ndata: {"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\#n\#n"#))
    fixture.handler.server.shutdown()
    await listening.value
}

@Test("a cancelled request ends the exchange with 202 and no body")
func cancelledRequestOverHTTP() async throws {
    let clock = TestClock()
    let handler = MCPHTTPHandler(
        server: try makeMCPServer(clock: clock), authenticator: BearerTokenAuthenticator(tokens: ["p": testToken]))
    let fixture = try HandlerFixture()
    let body = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"wait",\#(statelessMeta)}}"#
    let sink = RecordingSink()
    let request = fixture.request(body)
    let call = Task { await handler.respond(to: request, port: fixture.port, sink: sink) }
    await clock.waitForSleepers()
    let cancel = RecordingSink()
    await handler.respond(
        to: fixture.request(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#),
        port: fixture.port, sink: cancel)
    await call.value
    #expect(cancel.response?.status == .accepted)
    #expect(sink.response?.status == .accepted && sink.response?.body.isEmpty == true)
}

@Test("bearer tokens compare in constant time and can be rotated", .spec("MCP-13"))
func bearerTokens() {
    let authenticator = BearerTokenAuthenticator(tokens: ["a": "one", "b": "two", "empty": ""])
    #expect(authenticator.authenticate(authorizationHeader: "Bearer one") == "a")
    #expect(authenticator.authenticate(authorizationHeader: "bearer  two ") == "b")
    #expect(authenticator.authenticate(authorizationHeader: "Bearer ") == nil)
    #expect(authenticator.authenticate(authorizationHeader: "Bearer") == nil)
    #expect(authenticator.authenticate(authorizationHeader: nil) == nil)
    authenticator.setTokens(["c": "three"])
    #expect(authenticator.authenticate(authorizationHeader: "Bearer one") == nil)
    #expect(authenticator.authenticate(authorizationHeader: "Bearer three") == "c")
    #expect(BearerTokenAuthenticator.constantTimeEqual([1, 2], [1, 2]))
    #expect(!BearerTokenAuthenticator.constantTimeEqual([1, 2], [1, 3]))
    #expect(!BearerTokenAuthenticator.constantTimeEqual([1], [1, 2]))
    let token = BearerTokenAuthenticator.generateToken()
    #expect(token.count == 43 && !token.contains("+") && !token.contains("/") && !token.contains("="))
    #expect(BearerTokenAuthenticator.generateToken() != token)
}

@Test(
    "Host must be loopback with our port; Origin absent or loopback",
    arguments: [
        ("127.0.0.1:80", true), ("localhost:80", true), ("LOCALHOST:80", true), ("[::1]:80", true),
        ("127.0.0.1", false), ("127.0.0.1:81", false), ("[::1]", false), ("[::1:80", false), ("[::1]x", false),
        ("10.0.0.1:80", false), ("a:b:c", false), ("127.0.0.1:port", false), ("", false),
    ])
func hostPolicy(host: String, allowed: Bool) {
    #expect(LoopbackOriginPolicy.isAllowedHost(host, port: 80) == allowed)
}

@Test(
    "origin policy: absent, or loopback on the server's own port",
    arguments: [
        (nil, true), ("http://localhost:4567", true), ("https://[::1]:4567", true), ("http://127.0.0.1:4567", true),
        ("null", false), ("http://evil.example", false), ("http://localhost.evil.example", false),
        ("http://user@localhost:4567", false), ("http://localhost:4567/path", false), ("file://", false),
        ("chrome-extension://abc", false), ("http://localhost:x", false),
        // Another local port is another origin (L3): a page served by any other local program.
        ("http://localhost:3000", false), ("https://[::1]:8443", false), ("http://127.0.0.1", false),
    ] as [(String?, Bool)])
func originPolicy(origin: String?, allowed: Bool) {
    #expect(LoopbackOriginPolicy.isAllowedOrigin(origin, port: 4567) == allowed)
}

@Test("an origin without a port means its scheme's default port")
func originDefaultPorts() {
    #expect(LoopbackOriginPolicy.isAllowedOrigin("http://127.0.0.1", port: 80))
    #expect(LoopbackOriginPolicy.isAllowedOrigin("https://localhost", port: 443))
    #expect(!LoopbackOriginPolicy.isAllowedOrigin("https://localhost", port: 80))
}
