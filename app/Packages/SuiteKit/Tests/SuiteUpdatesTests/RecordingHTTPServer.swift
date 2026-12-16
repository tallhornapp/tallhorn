import Darwin
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Synchronization

/// A plain HTTP server on 127.0.0.1 that keeps every request as it arrived and answers what the test tells it to.
///
/// A real socket, because what the system adds to a request by itself shows nowhere else. Connections stay open until
/// the client closes them, as a web server's do, so a test can wait for that.
final class RecordingHTTPServer: Sendable {
    struct Request: Sendable {
        /// The request line and the headers, without the empty line that ends them.
        let head: String
        /// The server's own port, for an answer that names it.
        let port: Int

        private var lines: [String] { head.components(separatedBy: "\r\n") }
        var line: String { lines[0] }
        var target: String { line.split(separator: " ").dropFirst().first.map(String.init) ?? "" }
        /// By lower-case name. The values of a header sent twice are joined, so neither hides.
        var headers: [String: String] {
            let pairs = lines.dropFirst().map { line in
                let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                return (parts[0].lowercased(), parts.dropFirst().joined().trimmingCharacters(in: .whitespaces))
            }
            return Dictionary(pairs) { "\($0), \($1)" }
        }
    }

    /// The bytes to write, in pieces, and what happens to the connection after them.
    struct Answer: Sendable {
        var pieces: [[UInt8]] = []
        /// How long the server takes before each piece: a slow server, not a way to wait for the client.
        var pace = Duration.zero
        var closes = false

        static let silence = Answer()
        static let hangUp = Answer(closes: true)

        /// A whole answer. `length` is what `Content-Length` says when that isn't the body's own size, or nil for none.
        static func http(
            _ status: Int, _ headers: [String] = ["Content-Type: application/octet-stream"], body: [UInt8],
            length: Int?, closes: Bool = false
        ) -> Answer {
            var lines = ["HTTP/1.1 \(status) Answer"] + headers
            if let length { lines.append("Content-Length: \(length)") }
            return Answer(pieces: [Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body], closes: closes)
        }

        static func http(
            _ status: Int, _ headers: [String] = ["Content-Type: application/octet-stream"], body: String = ""
        ) -> Answer {
            http(status, headers, body: Array(body.utf8), length: body.utf8.count)
        }

        static func forward(to location: String, _ headers: [String] = []) -> Answer {
            http(302, ["Location: \(location)"] + headers)
        }
    }

    private enum Event: Sendable {
        case answered
        case clientClosed
        case leftOpen
    }

    /// Shared with the connections' threads.
    private final class Log: Sendable {
        let state = Mutex((requests: [Request](), bytesAfterRequests: 0))
        let events: AsyncStream<Event>
        let eventSink: AsyncStream<Event>.Continuation

        init() { (events, eventSink) = AsyncStream.makeStream() }

        func ended(_ how: Event, leaving bytes: Int) {
            state.withLock { $0.bytesAfterRequests += bytes }
            eventSink.yield(how)
        }
    }

    /// How long a client may leave its connection idle. The system drops a forgotten one by itself after 30 seconds,
    /// which mustn't pass for a client that closed it.
    private static let patienceInSeconds = 10

    private let log: Log
    private let server: TestTCPServer

    var port: Int { server.port }
    /// Every request so far, in the order they arrived.
    var requests: [Request] { log.state.withLock { $0.requests } }
    /// Bytes the client sent beyond its requests' headers (a body), counted when it closes the connection.
    var bytesAfterRequests: Int { log.state.withLock { $0.bytesAfterRequests } }

    init(answer: @escaping @Sendable (Request) -> Answer) {
        let log = Log()
        self.log = log
        server = TestTCPServer { Self.serve($0, log: log, answer: answer) }
    }

    private static func serve(_ socket: Int32, log: Log, answer: @Sendable (Request) -> Answer) {
        defer { close(socket) }
        var patience = timeval(tv_sec: patienceInSeconds, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        let port = LocalSockets.port(of: socket)
        var unread: [UInt8] = []
        while true {
            switch readHead(from: socket, unread: &unread) {
            case .failure(let end): return log.ended(end.event, leaving: unread.count)
            case .success(let head):
                let request = Request(head: head, port: port)
                log.state.withLock { $0.requests.append(request) }
                let answer = answer(request)
                for piece in answer.pieces {
                    if answer.pace > .zero { Thread.sleep(forTimeInterval: answer.pace / .seconds(1)) }
                    guard LocalSockets.writeAll(socket, piece) else {
                        return log.ended(.clientClosed, leaving: unread.count)
                    }
                }
                log.eventSink.yield(.answered)
                if answer.closes { return }
            }
        }
    }

    private struct ConnectionEnd: Error {
        let event: Event
    }

    /// The next request's head, or why there's no next one.
    private static func readHead(from socket: Int32, unread: inout [UInt8]) -> Result<String, ConnectionEnd> {
        while true {
            if let end = unread.firstRange(of: Array("\r\n\r\n".utf8)) {
                defer { unread.removeSubrange(..<end.upperBound) }
                return .success(String(decoding: unread[..<end.lowerBound], as: UTF8.self))
            }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let count = read(socket, &buffer, buffer.count)
            guard count > 0 else {
                let ranOutOfPatience = count < 0 && errno == EAGAIN
                return .failure(ConnectionEnd(event: ranOutOfPatience ? .leftOpen : .clientClosed))
            }
            unread += buffer[0..<count]
        }
    }

    /// Waits until the server has read a request and written what it will. False when the test ran out of time first.
    func hasAnswered() async -> Bool {
        for await event in log.events where event == .answered { return true }
        return false
    }

    /// Waits until a connection has ended. Whether the client closed it, and didn't leave it open.
    func clientHasClosed() async -> Bool {
        for await event in log.events where event != .answered { return event == .clientClosed }
        return false
    }

    /// The app's client, asking this server. The time limit is far away unless the test is about it.
    func client(
        asking path: String = "/latest.json", timeout: Duration = .seconds(50)
    ) throws -> HTTPLatestReleaseClient {
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
        return try HTTPLatestReleaseClient(
            url: url, userAgent: "Tallhorn", allowsPlainLoopback: true, timeout: timeout)
    }

    /// One check with a client of its own.
    func check(_ path: String = "/latest.json", timeout: Duration = .seconds(50)) async throws -> LatestRelease {
        try await client(asking: path, timeout: timeout).latest()
    }
}
