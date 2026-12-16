import Foundation
import MCPCore
import Synchronization
import os

/// Serves MCP over HTTP/1.1 on the loopback interface only (127.0.0.1 and ::1).
///
/// Built on BSD sockets + `DispatchSource` (accept) + `DispatchIO` (connection I/O) rather than
/// Network.framework: `NWListener` refuses a second listener on a port it already serves, even
/// on the other address family (EADDRINUSE, although the kernel allows the pair), so 127.0.0.1
/// and ::1 can't share a port. BSD sockets bind each loopback address explicitly
/// (`IPV6_V6ONLY`, never a wildcard) and report the ephemeral port synchronously. Peer
/// credentials don't matter here: the transport authenticates with a bearer token.
public final class LoopbackHTTPServer: Sendable {
    /// Port, path and resource limits.
    public struct Configuration: Sendable {
        /// 0 picks an ephemeral port; read `port` after `start()`.
        public var port: UInt16
        public var path: String
        /// One JSON-RPC message. Agents send queries and small batches of documents, never megabytes, and a decoded
        /// body takes many times its size in memory.
        public var maxBodyBytes: Int
        public var maxHeaderBytes: Int
        public var maxConnections: Int
        /// Bytes all connections together may hold for requests whose token checked out, from arrival until the body
        /// is decoded: it bounds how much arrives and is decoded at once, not what a decoded request keeps while it
        /// runs. A request that would go past it is refused with 503 and its connection closed. Never less than one
        /// maximal request.
        public var maxInFlightBytes: Int
        /// An idle keep-alive connection, or one that is slow to send a request, is closed after this.
        public var requestTimeout: Duration
        /// A new connection that hasn't delivered a request with a valid token within this is closed: peers without
        /// the token can't hold connections for long.
        public var firstRequestTimeout: Duration
        /// How long `stop()` lets in-flight requests finish before cancelling them.
        public var shutdownGracePeriod: Duration

        public init(
            port: UInt16 = 0, path: String = "/mcp", maxBodyBytes: Int = 2 * 1024 * 1024,
            maxHeaderBytes: Int = 16 * 1024, maxConnections: Int = 32, maxInFlightBytes: Int = 8 * 1024 * 1024,
            requestTimeout: Duration = .seconds(30), firstRequestTimeout: Duration = .seconds(5),
            shutdownGracePeriod: Duration = .seconds(5)
        ) {
            self.port = port
            self.path = path
            self.maxBodyBytes = maxBodyBytes
            self.maxHeaderBytes = maxHeaderBytes
            self.maxConnections = maxConnections
            self.maxInFlightBytes = max(maxInFlightBytes, maxBodyBytes + maxHeaderBytes)
            self.requestTimeout = requestTimeout
            self.firstRequestTimeout = min(firstRequestTimeout, requestTimeout)
            self.shutdownGracePeriod = shutdownGracePeriod
        }
    }

    /// Why the server couldn't start.
    public enum StartError: Error, Sendable, Hashable {
        case alreadyStarted
        /// Another socket holds the address on that port (`EADDRINUSE`).
        case addressInUse(address: String)
        case bindFailed(address: String, reason: String)
    }

    public let configuration: Configuration
    public let handler: MCPHTTPHandler
    private let budget: ByteBudget
    private let sleep: @Sendable (Duration) async throws -> Void
    private let queue = DispatchQueue(label: "com.suite.mcp.http")
    private let logger = Logger(subsystem: "com.suite.mcp", category: "http")

    private struct State {
        var listeners: [ListeningSocket] = []
        var port: UInt16 = 0
        var connections: [ObjectIdentifier: HTTPConnection] = [:]
        var started = false
        var stopping = false
        var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    public init<C: Clock>(
        configuration: Configuration = Configuration(), server: MCPServer, authenticator: BearerTokenAuthenticator,
        clock: C = ContinuousClock()
    ) where C.Duration == Duration {
        self.configuration = configuration
        self.handler = MCPHTTPHandler(server: server, authenticator: authenticator, path: configuration.path)
        self.budget = ByteBudget(limit: configuration.maxInFlightBytes)
        self.sleep = { duration in try await clock.sleep(for: duration) }
    }

    /// The bound port (valid after `start()`).
    public var port: UInt16 { state.withLock { $0.port } }

    /// Bytes connections hold against `maxInFlightBytes` right now (requests with a valid token, received and not
    /// yet decoded).
    public var inFlightBytes: Int { budget.inUse }

    /// `http://127.0.0.1:<port><path>`, the URL to give clients.
    public var endpointURL: URL? {
        URL(string: "http://127.0.0.1:\(port)\(configuration.path)")
    }

    public var connectionCount: Int { state.withLock { $0.connections.count } }

    /// Binds 127.0.0.1 and ::1 on the same port. With port 0 it retries a few ephemeral ports
    /// if ::1 is taken; an explicit port that can't be bound on both addresses fails, so another
    /// process can never squat the other address family.
    public func start() async throws(StartError) {
        let alreadyStarted = state.withLock { state in
            defer { state.started = true }
            return state.started
        }
        guard !alreadyStarted else { throw .alreadyStarted }
        var lastError = StartError.bindFailed(address: "127.0.0.1", reason: "not attempted")
        for _ in 0..<(configuration.port == 0 ? 5 : 1) {
            do throws(SocketError) {
                let ipv4 = try ListeningSocket(address: "127.0.0.1", port: configuration.port, queue: queue)
                let ipv6: ListeningSocket
                do throws(SocketError) {
                    ipv6 = try ListeningSocket(address: "::1", port: ipv4.port, queue: queue)
                } catch {
                    ipv4.cancel()
                    lastError = Self.startError(error, address: "::1")
                    continue
                }
                let port = ipv4.port
                state.withLock { state in
                    state.listeners = [ipv4, ipv6]
                    state.port = port
                }
                for listener in [ipv4, ipv6] {
                    listener.start { [weak self] descriptor in self?.accept(descriptor) }
                }
                logger.info("MCP HTTP server listening on loopback port \(port, privacy: .public)")
                return
            } catch {
                lastError = Self.startError(error, address: "127.0.0.1")
            }
        }
        state.withLock { $0.started = false }
        throw lastError
    }

    private static func startError(_ error: SocketError, address: String) -> StartError {
        error.code == EADDRINUSE
            ? .addressInUse(address: address) : .bindFailed(address: address, reason: error.description)
    }

    /// Stops accepting, lets in-flight requests finish for the grace period, then closes everything.
    public func stop() async {
        let (listeners, connections) = state.withLock { state in
            state.stopping = true
            defer { state.listeners = [] }
            return (state.listeners, Array(state.connections.values))
        }
        listeners.forEach { $0.cancel() }
        // Closed on the queue: a start right after this one returns must find the port free.
        for listener in listeners { await listener.waitUntilClosed() }
        for connection in connections { connection.closeIfIdle() }
        let sleep = self.sleep
        let grace = configuration.shutdownGracePeriod
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await sleep(grace) }
            group.addTask { await self.waitUntilDrained() }
            await group.next()
            group.cancelAll()
        }
        let remaining = state.withLock { Array($0.connections.values) }
        remaining.forEach { $0.close() }
        state.withLock { state in
            state.connections.removeAll()
            state.started = false
            state.stopping = false
            state.port = 0
        }
    }

    // MARK: - Accepting

    private func accept(_ descriptor: Int32) {
        guard ListeningSocket.peerIsLoopback(descriptor) else {
            logger.error("refused a non-loopback peer")
            Darwin.close(descriptor)
            return
        }
        let http = HTTPConnection(
            channel: SocketChannel(descriptor: descriptor, queue: queue), handler: handler, port: port,
            parser: HTTPRequestParser(
                maxHeaderBytes: configuration.maxHeaderBytes, maxBodyBytes: configuration.maxBodyBytes,
                admitsBody: { [authenticator = handler.authenticator] headers in
                    authenticator.authenticate(authorizationHeader: headers["authorization"]?.first) != nil
                }),
            requestTimeout: configuration.requestTimeout, firstRequestTimeout: configuration.firstRequestTimeout,
            budget: budget, sleep: sleep)
        let (admitted, evicted) = state.withLock { state -> (Bool, HTTPConnection?) in
            guard !state.stopping else { return (false, nil) }
            var evicted: HTTPConnection?
            if state.connections.count >= configuration.maxConnections {
                // Full: the oldest connection that never showed a valid token makes room, so peers without one
                // can't keep out those who have it. With none, the newcomer is refused.
                let anonymous = state.connections.values.filter { !$0.hasAuthenticated }
                guard let oldest = anonymous.min(by: { $0.serial < $1.serial }) else { return (false, nil) }
                state.connections.removeValue(forKey: ObjectIdentifier(oldest))
                evicted = oldest
            }
            state.connections[ObjectIdentifier(http)] = http
            return (true, evicted)
        }
        evicted?.close()
        guard admitted else {
            http.close()
            return
        }
        Task { [weak self] in
            await http.run()
            self?.remove(http)
        }
    }

    private func remove(_ connection: HTTPConnection) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.connections.removeValue(forKey: ObjectIdentifier(connection))
            guard state.connections.isEmpty else { return [] }
            defer { state.drainWaiters.removeAll() }
            return Array(state.drainWaiters.values)
        }
        waiters.forEach { $0.resume() }
    }

    /// Returns once no connection is open, or when the calling Task is cancelled.
    private func waitUntilDrained() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    guard !state.connections.isEmpty, !Task.isCancelled else { return true }
                    state.drainWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.drainWaiters.removeValue(forKey: id) }?.resume()
        }
    }
}

/// A limit on the bytes all connections hold at once. Reservations fit whole or fail.
final class ByteBudget: Sendable {
    let limit: Int
    private let state = Mutex((used: 0, peak: 0))

    init(limit: Int) { self.limit = max(0, limit) }

    /// Charges `count` bytes if they fit. Returns whether they did.
    func reserve(_ count: Int) -> Bool {
        state.withLock { state in
            guard count <= limit - state.used else { return false }
            state.used += count
            state.peak = max(state.peak, state.used)
            return true
        }
    }

    func release(_ count: Int) {
        state.withLock { $0.used = max(0, $0.used - count) }
    }

    var inUse: Int { state.withLock { $0.used } }

    /// The most ever held at once: what peers could make the server hold, which a later `inUse` can't show (tests).
    var peak: Int { state.withLock { $0.peak } }
}
