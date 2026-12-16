import Darwin
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Synchronization
import Testing

// The request, against a real socket on 127.0.0.1 (AC10's transport cases, AC11). No MongoDB and no internet, so these
// run with the unit tests. What the answer may say is tested in `LatestReleaseTests`.

private typealias Answer = RecordingHTTPServer.Answer
private typealias Request = RecordingHTTPServer.Request

private let releaseJSON = #"{"minimumMacOS":"15.0","version":"1.4.0"}"#
private let release = LatestRelease(version: AppVersion("1.4.0")!, minimumMacOS: AppVersion("15.0"))

/// The release in `count` bytes: spaces after it change nothing but its size.
private func releaseJSON(bytes count: Int) -> [UInt8] {
    Array(releaseJSON.utf8) + [UInt8](repeating: UInt8(ascii: " "), count: count - releaseJSON.utf8.count)
}

/// AC11. Every header is accounted for, each with its exact value, so nothing about the Mac, its language or the app's
/// version has a place to hide. The system may ask for a compressed answer, and leaves that out after a forward.
private func expectSaysNothing(_ request: Request, sourceLocation: SourceLocation = #_sourceLocation) {
    var headers = request.headers
    #expect(headers.removeValue(forKey: "host") == "127.0.0.1:\(request.port)", sourceLocation: sourceLocation)
    #expect(
        ["keep-alive", "close", nil].contains(headers.removeValue(forKey: "connection")?.lowercased()),
        sourceLocation: sourceLocation)
    #expect(
        ["gzip, deflate", nil].contains(headers.removeValue(forKey: "accept-encoding")), sourceLocation: sourceLocation)
    #expect(
        headers == ["user-agent": "Tallhorn", "accept": "application/json", "accept-language": "en"],
        sourceLocation: sourceLocation)
}

// MARK: What is sent

@Test("sends one GET that says nothing about the Mac", .spec("UPD-02"), .timeLimit(.minutes(1)))
func sendsOnePlainGet() async throws {
    let server = RecordingHTTPServer { _ in .http(200, body: releaseJSON) }
    #expect(try await server.check() == release)
    #expect(await server.clientHasClosed())
    #expect(server.requests.count == 1)
    let request = try #require(server.requests.first)
    #expect(request.line == "GET /latest.json HTTP/1.1")
    expectSaysNothing(request)
    #expect(server.bytesAfterRequests == 0)
}

/// Two servers, as the real chain has (the website, then the host of the file). Cookies belong to a host, not to a
/// port, so a client that kept them would send the first server's to the second.
@Test(
    "a cookie set by one hop isn't sent to the next, nor with the next check", .spec("UPD-02"), .timeLimit(.minutes(1)))
func sendsNoCookies() async throws {
    let cookie = "Set-Cookie: seen=1; Path=/"
    let host = RecordingHTTPServer { _ in .http(200, [cookie], body: releaseJSON) }
    let file = "http://127.0.0.1:\(host.port)/file"
    let site = RecordingHTTPServer { .forward(to: $0.target == "/latest.json" ? "/newest" : file, [cookie]) }
    let client = try site.client()
    #expect(try await client.latest() == release)
    #expect(try await client.latest() == release)
    #expect(site.requests.map(\.target) == ["/latest.json", "/newest", "/latest.json", "/newest"])
    #expect(host.requests.map(\.target) == ["/file", "/file"])
    for request in site.requests + host.requests { expectSaysNothing(request) }
}

@Test(
    "every check asks the server again, whatever it said about keeping the answer", .spec("UPD-02"),
    .timeLimit(.minutes(1)))
func keepsNoCache() async throws {
    let caching = [
        "Cache-Control: public, max-age=86400", "ETag: \"1\"", "Last-Modified: Tue, 15 Dec 2026 10:00:00 GMT",
    ]
    let server = RecordingHTTPServer { _ in .http(200, caching, body: releaseJSON) }
    let client = try server.client()
    #expect(try await client.latest() == release)
    #expect(try await client.latest() == release)
    #expect(server.requests.count == 2)
    for request in server.requests { expectSaysNothing(request) }
}

/// The last one asks as a proxy would, though no proxy is in between.
@Test(
    "a server that asks for a sign-in gets one GET and no answer to that", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [
        (401, "WWW-Authenticate: Basic realm=\"a\""),
        (401, "WWW-Authenticate: Digest realm=\"a\", nonce=\"b\", qop=\"auth\""), (401, "WWW-Authenticate: Negotiate"),
        (401, "WWW-Authenticate: NTLM"), (407, "Proxy-Authenticate: Basic realm=\"a\""),
    ])
func neverSignsIn(status: Int, challenge: String) async throws {
    let server = RecordingHTTPServer { _ in .http(status, [challenge], body: releaseJSON) }
    await #expect(throws: UpdateCheckError.status(status)) { try await server.check() }
    #expect(await server.clientHasClosed())
    #expect(server.requests.count == 1)
    for request in server.requests { expectSaysNothing(request) }
}

@Test(
    "a name and password in a forward's address are never sent", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [200, 401])
func dropsCredentialsOfAForward(status: Int) async throws {
    let server = RecordingHTTPServer { request in
        request.target == "/latest.json"
            ? .forward(to: "http://user:pw@127.0.0.1:\(request.port)/file")
            : .http(status, ["WWW-Authenticate: Basic realm=\"a\""], body: releaseJSON)
    }
    if status == 200 {
        #expect(try await server.check() == release)
    } else {
        await #expect(throws: UpdateCheckError.status(status)) { try await server.check() }
    }
    #expect(await server.clientHasClosed())
    #expect(server.requests.map(\.target) == ["/latest.json", "/file"])
    for request in server.requests { expectSaysNothing(request) }
}

// MARK: Forwards

/// Forwards to "/1", "/2" and so on, and serves the release at the last one.
private func chain(of forwards: Int) -> RecordingHTTPServer {
    RecordingHTTPServer { request in
        let hop = Int(request.target.dropFirst()) ?? 0
        return hop < forwards ? .forward(to: "/\(hop + 1)") : .http(200, body: releaseJSON)
    }
}

@Test("follows five forwards and refuses a sixth", .spec("UPD-02"), .timeLimit(.minutes(1)))
func capsForwards() async throws {
    let asked = ["/0", "/1", "/2", "/3", "/4", "/5"]
    let five = chain(of: 5)
    #expect(try await five.check("/0") == release)
    #expect(five.requests.map(\.target) == asked)
    for request in five.requests { expectSaysNothing(request) }

    let six = chain(of: 6)
    await #expect(throws: UpdateCheckError.tooManyForwards) { try await six.check("/0") }
    #expect(await six.clientHasClosed())
    #expect(six.requests.map(\.target) == asked)
}

/// GitHub's last hop is a signed address: changing one byte of its query makes it useless.
@Test("a forward's address is asked for exactly as it's given", .spec("UPD-02"), .timeLimit(.minutes(1)))
func keepsTheForwardsQuery() async throws {
    let signed = "/a%2Fb/1?sp=r&sig=ab%2Bc%2F9%3D&rscd=attachment%3B+filename%3Dlatest.json&se=2026-12-15T10%3A00%3A00Z"
    let server = RecordingHTTPServer { $0.target == signed ? .http(200, body: releaseJSON) : .forward(to: signed) }
    #expect(try await server.check() == release)
    #expect(server.requests.map(\.target) == ["/latest.json", signed])
}

/// `PORT` is the server's own, so a client that went along would reach it: a second request, and a valid answer.
@Test(
    "refuses a forward to http", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [
        "http://localhost:PORT/file", "HTTP://LOCALHOST:PORT/file", "//localhost:PORT/file",
        "http://127.0.0.1@localhost:PORT/file", "http://127.0.0.1:pw@localhost:PORT/file", "http://[::1]:PORT/file",
    ])
func refusesPlainForwards(location: String) async throws {
    let server = RecordingHTTPServer { request in
        request.target == "/latest.json"
            ? .forward(to: location.replacing("PORT", with: "\(request.port)")) : .http(200, body: releaseJSON)
    }
    await #expect(throws: UpdateCheckError.insecureAddress) { try await server.check() }
    #expect(await server.clientHasClosed())
    #expect(server.requests.map(\.target) == ["/latest.json"])
}

@Test(
    "refuses a forward away from the web", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [
        "ftp://127.0.0.1:PORT/file", "data:application/json,%7B%22version%22:%229.9.9%22%7D", "about:blank",
        "tallhorn://open",
    ])
func refusesOtherSchemes(location: String) async throws {
    let server = RecordingHTTPServer { .forward(to: location.replacing("PORT", with: "\($0.port)")) }
    await #expect(throws: UpdateCheckError.insecureAddress) { try await server.check() }
    #expect(server.requests.map(\.target) == ["/latest.json"])
}

/// The file holds a valid release, so any error means it wasn't read. Which one is left open: the system turns such a
/// forward down by itself, before the client's own rule is asked.
@Test("a forward to a file on the Mac isn't read", .spec("UPD-02"), .timeLimit(.minutes(1)))
func refusesForwardToAFile() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "latest-\(UUID().uuidString).json")
    try Data(releaseJSON.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let server = RecordingHTTPServer { _ in .forward(to: file.absoluteString) }
    await #expect(throws: UpdateCheckError.self) { try await server.check() }
    #expect(server.requests.map(\.target) == ["/latest.json"])
}

// MARK: Addresses

@Test(
    "the public initializer refuses an address that isn't https", .spec("UPD-02"),
    arguments: [
        "http://example.com/latest.json", "HTTP://example.com/latest.json", "http://127.0.0.1/latest.json",
        "http://localhost/latest.json", "ftp://example.com/latest.json", "file:///latest.json",
        "//example.com/latest.json", "latest.json",
    ])
func publicInitializerRefuses(address: String) throws {
    let url = try #require(URL(string: address))
    #expect(throws: UpdateCheckError.insecureAddress) { try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn") }
}

@Test(
    "the public initializer takes an https address", .spec("UPD-02"),
    arguments: ["https://example.com/latest.json", "HTTPS://example.com/latest.json"])
func publicInitializerAccepts(address: String) throws {
    let url = try #require(URL(string: address))
    #expect(throws: Never.self) { try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn") }
}

@Test(
    "the tests' way in opens nothing but 127.0.0.1", .spec("UPD-02"),
    arguments: [
        "http://example.com/a", "http://localhost/a", "http://127.0.0.2/a", "http://127.0.0.1.example.com/a",
        "http://127.0.0.1@example.com/a", "http://[::1]/a",
    ])
func loopbackFlagStaysNarrow(address: String) throws {
    let url = try #require(URL(string: address))
    #expect(throws: UpdateCheckError.insecureAddress) {
        try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn", allowsPlainLoopback: true, timeout: .seconds(1))
    }
}

// MARK: Which answers count

/// Each body is a valid release, so only the status can refuse it.
@Test(
    "only status 200 counts", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [201, 202, 203, 204, 206, 302, 400, 403, 404, 410, 429, 500, 503])
func onlyStatus200(status: Int) async throws {
    let server = RecordingHTTPServer { _ in
        status == 204 ? .http(204, [], body: [], length: nil) : .http(status, body: releaseJSON)
    }
    await #expect(throws: UpdateCheckError.status(status)) { try await server.check() }
    #expect(await server.clientHasClosed())
    #expect(server.requests.count == 1)
}

@Test("the last status counts, not the forward's", .spec("UPD-02"), .timeLimit(.minutes(1)))
func lastStatusCounts() async throws {
    let server = RecordingHTTPServer {
        $0.target == "/latest.json" ? .forward(to: "/file") : .http(404, body: releaseJSON)
    }
    await #expect(throws: UpdateCheckError.status(404)) { try await server.check() }
    #expect(server.requests.map(\.target) == ["/latest.json", "/file"])
}

@Test(
    "reads a file served as application/octet-stream, or as anything else", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [
        ["Content-Type: application/octet-stream", "Content-Disposition: attachment; filename=latest.json"],
        ["Content-Type: text/html; charset=utf-8"], ["Content-Type: image/png"], [],
    ])
func ignoresContentType(headers: [String]) async throws {
    let server = RecordingHTTPServer { _ in .http(200, headers, body: releaseJSON) }
    #expect(try await server.check() == release)
}

@Test(
    "an answer with status 200 that isn't a release fails the check", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: [
        "", "<!doctype html><title>1.4.0</title>", #"["1.4.0"]"#, #"{"minimumMacOS":"15.0"}"#, #"{"version":1.4}"#,
        #"{"version":"1.4.0 <b>"}"#, #"{"version":"1.4.0","minimumMacOS":"15.0-beta"}"#,
    ])
func refusesOtherFiles(body: String) async throws {
    let server = RecordingHTTPServer { _ in .http(200, body: body) }
    await #expect(throws: UpdateCheckError.invalid) { try await server.check() }
}

// MARK: Size

/// The ways a server can send a file. Only the first says beforehand how long the file is.
private enum Sending: CaseIterable {
    case withLength
    case chunked
    case untilClosed
    case compressed

    func answer(_ body: [UInt8]) throws -> Answer {
        let type = "Content-Type: application/json"
        switch self {
        case .withLength: return .http(200, [type], body: body, length: body.count)
        case .chunked:
            let chunk = Array("\(String(body.count, radix: 16))\r\n".utf8) + body + Array("\r\n0\r\n\r\n".utf8)
            return .http(200, [type, "Transfer-Encoding: chunked"], body: chunk, length: nil)
        case .untilClosed: return .http(200, [type, "Connection: close"], body: body, length: nil, closes: true)
        case .compressed:
            let packed = try gzip(body)
            return .http(200, [type, "Content-Encoding: gzip"], body: packed, length: packed.count)
        }
    }
}

/// A gzip file around Foundation's raw deflate.
private func gzip(_ bytes: [UInt8]) throws -> [UInt8] {
    let deflated = try (Data(bytes) as NSData).compressed(using: .zlib)
    let checksum = ~bytes.reduce(~UInt32(0)) { sum, byte in
        (0..<8).reduce(sum ^ UInt32(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 }
    }
    let trailer = [checksum, UInt32(bytes.count)].flatMap { number in
        (0..<4).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) }
    }
    return [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF] + Array(deflated as Data) + trailer
}

/// Compressed, both are well under a hundred bytes: the limit is on what the app would have to hold.
@Test("accepts 16,384 bytes and refuses 16,385", .spec("UPD-02"), .timeLimit(.minutes(1)), arguments: Sending.allCases)
private func capsTheSize(sending: Sending) async throws {
    let largest = try sending.answer(releaseJSON(bytes: 16_384))
    #expect(try await RecordingHTTPServer { _ in largest }.check() == release)
    let tooLarge = try sending.answer(releaseJSON(bytes: 16_385))
    await #expect(throws: UpdateCheckError.tooLarge) { try await RecordingHTTPServer { _ in tooLarge }.check() }
}

/// The rest never comes, so a client that collects the whole file before it looks at its size waits for it in vain.
@Test("stops at the limit without waiting for the rest", .spec("UPD-02"), .timeLimit(.minutes(1)))
func stopsReadingAtTheLimit() async throws {
    let server = RecordingHTTPServer { _ in
        .http(200, ["Content-Type: application/json"], body: releaseJSON(bytes: 20_000), length: 1_000_000_000)
    }
    await #expect(throws: UpdateCheckError.tooLarge) { try await server.check(timeout: .seconds(20)) }
    #expect(await server.clientHasClosed())
}

// MARK: When it doesn't work

/// The limit covers the check, not each step: no forward and no piece of the slow file takes as long as the limit.
@Test(
    "gives up after its time limit", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: ["never answers", "three slow forwards", "a file that trickles in"])
func givesUpInTime(server behaviour: String) async throws {
    let server = RecordingHTTPServer { request in
        switch behaviour {
        case "never answers": return .silence
        case "three slow forwards":
            let hop = Int(request.target.dropFirst()) ?? 0
            var answer = hop < 3 ? Answer.forward(to: "/\(hop + 1)") : .http(200, body: releaseJSON)
            answer.pace = .milliseconds(100)
            return answer
        default:
            var answer = Answer.http(200, ["Content-Type: application/json"], body: releaseJSON)
            answer.pieces = answer.pieces[0].map { [$0] }
            answer.pace = .milliseconds(20)
            return answer
        }
    }
    await #expect(throws: UpdateCheckError.timedOut) { try await server.check("/0", timeout: .milliseconds(200)) }
    #expect(await server.clientHasClosed())
}

/// The app's own client, so its own time limit, in real time: nothing else would notice another number. The server
/// never answers the TLS handshake.
@Test(
    "the app's own check speaks TLS and gives up after 15 seconds", .spec("UPD-02"), .tags(.slow),
    .timeLimit(.minutes(1)))
func givesUpAfterFifteenSeconds() async throws {
    let (listener, port) = LocalSockets.listener()
    defer { close(listener) }
    let url = try #require(URL(string: "https://127.0.0.1:\(port)/latest.json"))
    let client = try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn")
    let time = await ContinuousClock().measure {
        await #expect(throws: UpdateCheckError.timedOut) { try await client.latest() }
    }
    #expect(time > .seconds(14) && time < .seconds(25), "\(time)")

    // What it sent meanwhile is still waiting to be read.
    try #require(LocalSockets.waitForConnection(on: listener, timeoutSeconds: 1))
    let connection = accept(listener, nil, nil)
    defer { close(connection) }
    let tlsHandshake: UInt8 = 0x16
    #expect(LocalSockets.read(connection, count: 1) == [tlsHandshake])
}

/// Requests aren't counted here: the system asks again by itself when a connection drops before any answer.
@Test("a server that can't be reached, or hangs up, is unreachable", .spec("UPD-02"), .timeLimit(.minutes(1)))
func reportsUnreachable() async throws {
    let url = try #require(URL(string: "http://127.0.0.1:1/latest.json"))
    let client = try HTTPLatestReleaseClient(
        url: url, userAgent: "Tallhorn", allowsPlainLoopback: true, timeout: .seconds(50))
    await #expect(throws: UpdateCheckError.unreachable) { try await client.latest() }

    let server = RecordingHTTPServer { _ in .hangUp }
    await #expect(throws: UpdateCheckError.unreachable) { try await server.check() }
}

/// Anyone on the network can answer with a certificate of their own making.
@Test(
    "a server whose certificate the Mac doesn't trust gets no request", .spec("UPD-02"), .timeLimit(.minutes(1)))
func refusesUntrustedServer() async throws {
    let server = try await SelfSignedServer(answering: releaseJSON)
    let client = try HTTPLatestReleaseClient(url: server.url, userAgent: "Tallhorn")
    await #expect(throws: UpdateCheckError.unreachable) { try await client.latest() }
    #expect(await server.nextConnectionsRequest() == "")

    // The server would have answered: someone who trusts it gets the file.
    let session = URLSession(configuration: .ephemeral, delegate: TrustsAnyone(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (body, _) = try await session.data(from: server.url)
    #expect(String(decoding: body, as: UTF8.self) == releaseJSON)
}

/// What the rules answer to a question that no server here can ask in earnest.
private func answer(
    to space: URLProtectionSpace, after response: HTTPURLResponse? = nil
) throws -> (disposition: URLSession.AuthChallengeDisposition, hasCredential: Bool, refusal: UpdateCheckError?) {
    let url = try #require(URL(string: "https://127.0.0.1:1/latest.json"))
    let rules = CheckRules(client: try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn"))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let challenge = URLAuthenticationChallenge(
        protectionSpace: space,
        proposedCredential: URLCredential(user: "person", password: "password", persistence: .none),
        previousFailureCount: 0, failureResponse: response, error: nil, sender: NoSender())
    let answer = Mutex<(URLSession.AuthChallengeDisposition, Bool)?>(nil)
    rules.urlSession(session, task: session.dataTask(with: url), didReceive: challenge) { disposition, credential in
        answer.withLock { $0 = (disposition, credential != nil) }
    }
    let (disposition, hasCredential) = try #require(answer.withLock { $0 })
    return (disposition, hasCredential, rules.refusal)
}

/// Asked of the rules directly: no server here has a certificate the Mac trusts, and the others never get this far.
@Test(
    "a server that asks for a certificate gets none, and the system judges the server's own", .spec("UPD-02"),
    arguments: [
        (NSURLAuthenticationMethodClientCertificate, URLSession.AuthChallengeDisposition.rejectProtectionSpace),
        (NSURLAuthenticationMethodServerTrust, .performDefaultHandling),
    ])
func answersTLSQuestions(method: String, expected: URLSession.AuthChallengeDisposition) throws {
    let given = try answer(
        to: URLProtectionSpace(
            host: "127.0.0.1", port: 1, protocol: "https", realm: nil, authenticationMethod: method))
    #expect(given.disposition == expected)
    #expect(!given.hasCredential)
    #expect(given.refusal == nil)
}

/// Where a network lets nothing out without one, refusing it here would end every check.
@Test("signing in to the Mac's own proxy is left to the system", .spec("UPD-02"))
func leavesTheProxyToTheSystem() throws {
    let proxy = URLProtectionSpace(
        proxyHost: "127.0.0.1", port: 1, type: NSURLProtectionSpaceHTTPSProxy, realm: "Office",
        authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
    let url = try #require(URL(string: "https://127.0.0.1:1/latest.json"))
    let given = try answer(
        to: proxy, after: HTTPURLResponse(url: url, statusCode: 407, httpVersion: nil, headerFields: nil))
    #expect(given.disposition == .performDefaultHandling)
    #expect(!given.hasCredential)
    #expect(given.refusal == nil)
}

/// What did arrive would pass as a release of its own.
@Test("an answer cut short isn't a release", .spec("UPD-02"), .timeLimit(.minutes(1)))
func refusesHalfAnAnswer() async throws {
    let server = RecordingHTTPServer { _ in
        .http(
            200, ["Content-Type: application/json"], body: Array(releaseJSON.utf8),
            length: releaseJSON.utf8.count + 1, closes: true)
    }
    await #expect(throws: UpdateCheckError.unreachable) { try await server.check() }
}

@Test(
    "a cancelled check throws .cancelled and closes its connection", .spec("UPD-02"), .timeLimit(.minutes(1)),
    arguments: ["before any answer", "in the middle of the file"])
func cancelStopsTheCheck(moment: String) async throws {
    let server = RecordingHTTPServer { _ in
        moment == "before any answer"
            ? .silence
            : .http(200, ["Content-Type: application/json"], body: Array(releaseJSON.utf8), length: 1_000)
    }
    let check = Task { try await server.check() }
    #expect(await server.hasAnswered())
    check.cancel()
    await #expect(throws: UpdateCheckError.cancelled) { try await check.value }
    #expect(await server.clientHasClosed())
}

@Test("a check in a task that's already cancelled throws .cancelled", .spec("UPD-02"), .timeLimit(.minutes(1)))
func cancelledBeforeItStarts() async throws {
    let server = RecordingHTTPServer { _ in .http(200, body: releaseJSON) }
    let check = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await server.check()
    }
    await #expect(throws: UpdateCheckError.cancelled) { try await check.value }
}
