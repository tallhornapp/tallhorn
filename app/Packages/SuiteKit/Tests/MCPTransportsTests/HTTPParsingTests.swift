import Foundation
import MCPTransports
import Testing

private func parse(_ text: String, maxBody: Int = 100) -> (HTTPRequestParser.Result, Data) {
    var buffer = Data(text.utf8)
    let result = HTTPRequestParser(maxHeaderBytes: 200, maxBodyBytes: maxBody).parse(&buffer)
    return (result, buffer)
}

@Test("a complete request is parsed and removed from the buffer, leaving pipelined bytes")
func parsesRequest() throws {
    let raw = "POST /mcp?x=1 HTTP/1.1\r\nHost: 127.0.0.1:9\r\nX-A: 1\r\nx-a: 2\r\nContent-Length: 4\r\n\r\nbodyGET"
    let (result, rest) = parse(raw)
    guard case .request(let request) = result else {
        Issue.record("expected a request, got \(result)")
        return
    }
    #expect(request.method == "POST" && request.path == "/mcp" && request.version == "HTTP/1.1")
    #expect(request.headers["x-a"] == ["1", "2"])
    #expect(request.header("HOST") == "127.0.0.1:9")
    #expect(request.body == Data("body".utf8))
    #expect(rest == Data("GET".utf8))
    #expect(request.keepAlive)
}

@Test(
    "malformed or oversized requests are refused with the right status",
    arguments: [
        ("GET /mcp HTTP/1.1\r\nHost: a", 0),
        ("GET /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc", 0),
        ("BROKEN\r\n\r\n", 400),
        ("GET mcp HTTP/1.1\r\n\r\n", 400),
        ("GET /mcp HTTP/2\r\n\r\n", 505),
        ("GET /mcp HTTP/1.1\r\nno colon\r\n\r\n", 400),
        ("GET /mcp HTTP/1.1\r\nbad name: x\r\n\r\n", 400),
        ("GET /mcp HTTP/1.1\r\n: x\r\n\r\n", 400),
        ("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 411),
        ("GET /mcp HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", 400),
        ("POST /mcp HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400),
        ("POST /mcp HTTP/1.1\r\nContent-Length: -1\r\n\r\n", 400),
        ("POST /mcp HTTP/1.1\r\nContent-Length: ５\r\n\r\n", 400),
        ("POST /mcp HTTP/1.1\r\nContent-Length: 101\r\n\r\n", 413),
        ("GET /mcp HTTP/1.1\r\nX: \(String(repeating: "a", count: 300))\r\n\r\n", 431),
        ("GET /mcp HTTP/1.1\r\nX: \(String(repeating: "a", count: 300))", 431),
    ])
func refusals(raw: String, status: Int) {
    let (result, _) = parse(raw)
    switch result {
    case .needMore: #expect(status == 0)
    case .failure(let failure, _): #expect(failure.code == status)
    case .request: Issue.record("unexpected request")
    }
}

@Test("non-UTF-8 headers are refused")
func binaryHeaders() {
    var buffer = Data("GET /mcp HTTP/1.1\r\nX: ".utf8) + Data([0xFF, 0xFE]) + Data("\r\n\r\n".utf8)
    #expect(HTTPRequestParser().parse(&buffer) == .failure(.badRequest, "Header section is not UTF-8"))
}

@Test("keep-alive follows the HTTP version and Connection header")
func keepAlive() {
    #expect(!HTTPRequest(method: "GET", path: "/", headers: ["connection": ["Close"]]).keepAlive)
    #expect(!HTTPRequest(method: "GET", path: "/", version: "HTTP/1.0").keepAlive)
    #expect(
        HTTPRequest(method: "GET", path: "/", version: "HTTP/1.0", headers: ["connection": ["keep-alive"]]).keepAlive)
    #expect(HTTPRequest(method: "GET", path: "/", headers: ["connection": ["upgrade, keep-alive"]]).keepAlive)
}

@Test("responses serialize with length, security headers and connection handling")
func responseSerialization() {
    let response = HTTPResponse.json(.ok, Data("{}".utf8), headers: [("Mcp-Session-Id", "s")])
    let text = String(decoding: response.serialized(keepAlive: true), as: UTF8.self)
    #expect(text.hasPrefix("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMcp-Session-Id: s\r\n"))
    #expect(text.contains("Content-Length: 2\r\n") && text.contains("X-Content-Type-Options: nosniff"))
    #expect(text.contains("Cache-Control: no-store") && text.hasSuffix("Connection: keep-alive\r\n\r\n{}"))
    let stream = String(decoding: response.serialized(keepAlive: true, streaming: true), as: UTF8.self)
    #expect(!stream.contains("Content-Length") && stream.contains("Connection: close"))
    #expect(response.value(of: "mcp-session-id") == "s" && response.value(of: "x") == nil)
    #expect(response == HTTPResponse.json(.ok, Data("{}".utf8), headers: [("Mcp-Session-Id", "s")]))
    #expect(response != HTTPResponse.text(.ok, "{}"))
    #expect(Set([response, response]).count == 1)
    #expect(HTTPStatus.serviceUnavailable.code == 503 && HTTPStatus.requestTimeout.code == 408)
}

@Test("a body still to come is refused when the headers don't authenticate", .spec("MCP-13"))
func bodyAdmission() {
    let parser = HTTPRequestParser(admitsBody: { $0["authorization"] == ["Bearer ok"] })
    var partial = Data("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{".utf8)
    #expect(parser.parse(&partial) == .failure(.unauthorized, "Unauthorized"))
    var authorized = Data("POST /mcp HTTP/1.1\r\nAuthorization: Bearer ok\r\nContent-Length: 10\r\n\r\n{".utf8)
    #expect(parser.parse(&authorized) == .needMore)
    // A complete request is left to the handler, which answers 401 with the proper headers.
    var complete = Data("POST /mcp HTTP/1.1\r\nContent-Length: 1\r\n\r\n{".utf8)
    guard case .request = parser.parse(&complete) else {
        Issue.record("expected a request")
        return
    }
}
