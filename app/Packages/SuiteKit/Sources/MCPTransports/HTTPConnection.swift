import Foundation
import Synchronization
import os

/// One accepted TCP connection: reads requests (keep-alive, pipelining), runs each through the
/// handler, writes responses, and cancels the in-flight handler if the peer disconnects.
///
/// A request whose token checks out is charged to the server-wide `ByteBudget` as its bytes are read, and gives them
/// back once its body is decoded: many large bodies at once can't arrive and be decoded together (decoded JSON takes
/// many times the bytes it came in), a peer without the token can't use the budget up for those who have it, and a
/// request that waits (for an approval, or a stream) holds none of it. A request that doesn't fit is refused with 503.
/// A request without a valid token is answered and the connection closed: anyone on this Mac can send those, and they
/// mustn't keep one of the few connections open.
final class HTTPConnection: HTTPResponseSink, Sendable {
    /// Names this connection to the handler: a request id must be unique on it, and a cancel sent on it finds its
    /// request directly.
    let id = UUID().uuidString
    /// Increases with every connection made, so the server can tell which is oldest.
    let serial = HTTPConnection.serials.wrappingAdd(1, ordering: .relaxed).newValue
    private static let serials = Atomic<Int>(0)
    private let channel: SocketChannel
    private let handler: MCPHTTPHandler
    private let port: UInt16
    private let parser: HTTPRequestParser
    private let requestTimeout: Duration
    private let firstRequestTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let budget: ByteBudget
    private let chunks = ChunkQueue()
    private let logger = Logger(subsystem: "com.suite.mcp", category: "http")

    private struct State {
        /// Bytes received and not yet taken by the reading loop.
        var buffered = 0
        /// Bytes of the request being read or decoded that are charged to the server-wide budget.
        var held = 0
        var peerClosed = false
        var closed = false
        var busy = false
        var streaming = false
        /// Whether the response to the request being served keeps the connection open.
        var keepAlive = true
        /// A request on this connection has shown a valid token.
        var authenticated = false
        var currentRequest: Task<Void, Never>?
    }

    private let state = Mutex(State())

    init(
        channel: SocketChannel, handler: MCPHTTPHandler, port: UInt16, parser: HTTPRequestParser,
        requestTimeout: Duration, firstRequestTimeout: Duration? = nil, budget: ByteBudget,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.channel = channel
        self.handler = handler
        self.port = port
        self.parser = parser
        self.requestTimeout = requestTimeout
        self.firstRequestTimeout = min(firstRequestTimeout ?? requestTimeout, requestTimeout)
        self.budget = budget
        self.sleep = sleep
    }

    /// Serves requests until the peer closes, a request asks to close, or the server stops.
    func run() async {
        channel.startReading(
            onData: { [weak self] data in self?.received(data) }, onEnd: { [weak self] in self?.peerDidClose() })
        var buffer = Data()
        while !state.withLock({ $0.closed }) {
            // Until a request shows a valid token, the connection has the short first-request deadline.
            let timer = startTimer(after: hasAuthenticated ? requestTimeout : firstRequestTimeout)
            let read = await readRequest(&buffer)
            timer.cancel()
            guard let (request, size) = read else { break }
            let keepAlive = request.keepAlive && isAuthenticated(request.headers)
            state.withLock { state in
                state.busy = true
                state.keepAlive = keepAlive
            }
            let id = self.id
            let task = Task {
                await handler.respond(to: request, port: port, peer: id, sink: self) { [weak self] in
                    self?.release(size)
                }
            }
            // A request read just as the connection closed runs cancelled: it's recorded, and changes nothing.
            let alreadyClosed = state.withLock { state in
                state.currentRequest = task
                return state.peerClosed || state.closed
            }
            if alreadyClosed { task.cancel() }
            await task.value
            let keepGoing = state.withLock { state in
                state.busy = false
                state.currentRequest = nil
                return !state.peerClosed && !state.streaming && !state.closed
            }
            // A request refused before its body was decoded still holds its bytes.
            release(size)
            guard keepGoing, keepAlive else { break }
        }
        close()
    }

    /// Gives a request's bytes back to the budget.
    private func release(_ count: Int) {
        let released = state.withLock { state in
            let amount = min(count, state.held)
            state.held -= amount
            return amount
        }
        budget.release(released)
    }

    private enum Charge {
        case charged
        case closed
        case overBudget
    }

    /// Charges `count` more bytes of the request being read to the budget.
    private func charge(_ count: Int) -> Charge {
        guard count > 0 else { return .charged }
        return state.withLock { state in
            // Checked under the lock `close()` takes: nothing is charged after it gave everything back.
            guard !state.closed else { return .closed }
            guard budget.reserve(count) else { return .overBudget }
            state.held += count
            return .charged
        }
    }

    /// Charges the next `count` bytes of a request whose token checked out (the connection has authenticated). When
    /// they don't fit, the request is refused (503, recorded like other refusals) and the connection closed: false.
    /// After the connection closed nothing is charged, but a complete request still goes on, to be served cancelled
    /// and so recorded.
    private func charge(_ count: Int, credentialID: String) async -> Bool {
        state.withLock { $0.authenticated = true }
        switch charge(count) {
        case .charged, .closed:
            return true
        case .overBudget:
            logger.notice("refused a request: the server's in-flight bytes are used up")
            await handler.recordRefused(.serviceUnavailable, credentialID: credentialID, peer: id)
            _ = await send(.text(.serviceUnavailable, "The server is busy. Try again in a moment."), keepAlive: false)
            close()
            return false
        }
    }

    /// Whether a request on this connection has shown a valid token.
    var hasAuthenticated: Bool { state.withLock { $0.authenticated } }

    /// Closes the connection unless a request is being served (graceful stop).
    func closeIfIdle() {
        let idle = state.withLock { state in
            if !state.busy { state.closed = true }
            return !state.busy
        }
        if idle { close() }
    }

    /// Closes the connection and cancels any request in flight.
    func close() {
        // Closed and emptied at once: nothing is charged after this, and a request still finishing finds nothing
        // left to give back.
        let (task, held) = state.withLock { state in
            state.closed = true
            defer { state.held = 0 }
            return (state.currentRequest, state.held)
        }
        task?.cancel()
        chunks.finish()
        channel.close()
        budget.release(held)
    }

    // MARK: - Reading

    /// The next request and how many received bytes it took, or nil when the connection is done. Once its header
    /// section shows a valid token, the request's bytes are charged to the budget as they're read; a request without
    /// one is never charged (the parser refuses its body).
    private func readRequest(_ buffer: inout Data) async -> (HTTPRequest, Int)? {
        let start = buffer.count
        var received = 0
        // Known once the header section is complete: the credential the request's token names, or nil without one.
        var credentialID: String??
        var charged = 0
        while true {
            switch parser.parse(&buffer) {
            case .request(let request):
                let size = start + received - buffer.count
                if let credentialID = credentialID ?? credential(request.headers),
                    await !charge(size - charged, credentialID: credentialID)
                {
                    return nil
                }
                return (request, size)
            case .failure(let status, let message):
                // Read leniently: the header section may be what's malformed or too large.
                let authorization = parser.authorization(in: buffer)
                if let credentialID = handler.authenticator.authenticate(authorizationHeader: authorization) {
                    await handler.recordRefused(status, credentialID: credentialID, peer: id)
                }
                _ = await send(.text(status, message), keepAlive: false)
                return nil
            case .needMore:
                if credentialID == nil, let headers = parser.headers(in: buffer) {
                    credentialID = .some(credential(headers))
                }
                // Everything buffered belongs to this request: it isn't complete yet.
                if case .some(.some(let credentialID)) = credentialID {
                    guard await charge(buffer.count - charged, credentialID: credentialID) else { return nil }
                    charged = buffer.count
                }
                guard let chunk = await chunks.next() else { return nil }
                state.withLock { $0.buffered -= chunk.count }
                received += chunk.count
                buffer.append(chunk)
            }
        }
    }

    private func credential(_ headers: [String: [String]]) -> String? {
        handler.authenticator.authenticate(authorizationHeader: headers["authorization"]?.first)
    }

    private func isAuthenticated(_ headers: [String: [String]]) -> Bool { credential(headers) != nil }

    /// Bytes from the socket, for the reading loop. A peer sending more than one maximal request ahead is closed;
    /// bytes that arrive after the connection closed are dropped.
    func received(_ data: Data) {
        let limit = parser.maxBodyBytes + parser.maxHeaderBytes
        let accepted: Bool? = state.withLock { state in
            guard !state.closed else { return nil }
            state.buffered += data.count
            return state.buffered <= limit
        }
        switch accepted {
        case true?: chunks.yield(data)
        case false?: close()
        case nil: break
        }
    }

    private func peerDidClose() {
        let task = state.withLock { state in
            state.peerClosed = true
            return state.currentRequest
        }
        chunks.finish()
        // The client went away: stop the work it asked for (approvals included, which fail closed).
        task?.cancel()
    }

    /// Closes the connection if no complete request arrives in time (idle keep-alive, slow senders).
    private func startTimer(after timeout: Duration) -> Task<Void, Never> {
        let sleep = self.sleep
        return Task { [weak self] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            self?.logger.debug("closing an idle HTTP connection")
            self?.close()
        }
    }

    // MARK: - HTTPResponseSink

    func send(_ response: HTTPResponse) async -> Bool {
        await send(response, keepAlive: state.withLock { $0.keepAlive })
    }

    private func send(_ response: HTTPResponse, keepAlive: Bool) async -> Bool {
        await write(response.serialized(keepAlive: keepAlive))
    }

    func startStream(_ head: HTTPResponse) async -> Bool {
        state.withLock { $0.streaming = true }
        return await write(head.serialized(keepAlive: false, streaming: true))
    }

    func sendChunk(_ data: Data) async -> Bool {
        await write(data)
    }

    private func write(_ data: Data) async -> Bool {
        guard !state.withLock({ $0.closed }) else { return false }
        return await channel.write(data)
    }
}

/// Bytes received but not yet parsed, handed from the receive callback to the reading loop.
/// Single consumer.
final class ChunkQueue: Sendable {
    private struct State {
        var chunks: [Data] = []
        var finished = false
        var waiter: CheckedContinuation<Data?, Never>?
    }

    private let state = Mutex(State())

    func yield(_ data: Data) {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            guard !state.finished else { return nil }
            if let waiter = state.waiter.take() { return waiter }
            state.chunks.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func finish() {
        let waiter = state.withLock { state in
            state.finished = true
            return state.waiter.take()
        }
        waiter?.resume(returning: nil)
    }

    /// The next chunk, or `nil` once finished and drained.
    func next() async -> Data? {
        await withCheckedContinuation { continuation in
            let immediate: Data?? = state.withLock { state in
                if !state.chunks.isEmpty { return .some(state.chunks.removeFirst()) }
                if state.finished { return .some(nil) }
                state.waiter = continuation
                return .none
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }
}
