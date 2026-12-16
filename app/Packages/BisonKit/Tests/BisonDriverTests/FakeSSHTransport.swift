import Foundation
import SuiteSSH
import Synchronization

/// An `SSHTransport` the test drives: `start()` checks the host key with the configuration's policy, as the real
/// tunnel does, then ends as scripted. A ready transport can be dropped later, like a server going away.
final class FakeSSHTransport: SSHTransport {
    enum Script: Sendable {
        /// Signs in and forwards, presenting `hostKey`.
        case ready(hostKey: SSHHostKey)
        /// Fails before the handshake (no host key seen).
        case failConnecting(SSHError)
        /// Presents `hostKey`, then fails signing in.
        case failSigningIn(SSHError, hostKey: SSHHostKey)
        /// Stays connecting until stopped or cancelled.
        case hang
    }

    let configuration: SSHTunnelConfiguration
    private let script: Script
    private let shared = Mutex(Shared())

    private struct Shared {
        var state = SSHTunnelState.idle
        var subscribers: [UUID: AsyncStream<SSHTunnelState>.Continuation] = [:]
        var hanging: CheckedContinuation<Void, Never>?
        var stopsLate = false
        var stopRequested = false
        var stopWaiters: [CheckedContinuation<Void, Never>] = []
        var stopCalls = 0
        var listenerOpenWhenStopped: Bool?
    }

    init(configuration: SSHTunnelConfiguration, script: Script) {
        self.configuration = configuration
        self.script = script
    }

    var state: SSHTunnelState { shared.withLock { $0.state } }

    /// How many times `stop()` was called.
    var stopCalls: Int { shared.withLock { $0.stopCalls } }

    /// Whether the shared listener was still open when a late stop finished (see `stopLate()`).
    var listenerOpenWhenStopped: Bool? { shared.withLock { $0.listenerOpenWhenStopped } }

    func stateUpdates() -> AsyncStream<SSHTunnelState> {
        let (stream, continuation) = AsyncStream<SSHTunnelState>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            _ = self?.shared.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        let ended = shared.withLock { shared in
            continuation.yield(shared.state)
            if !shared.state.isTerminal { shared.subscribers[id] = continuation }
            return shared.state.isTerminal
        }
        if ended { continuation.finish() }
        return stream
    }

    func start() async throws(SSHError) -> Int {
        guard move(to: .connecting) else { throw .cancelled }
        switch script {
        case .failConnecting(let error):
            move(to: .failed(error))
            throw error
        case .hang:
            await withTaskCancellationHandler {
                await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
                    let ended = shared.withLock { shared in
                        if shared.state.isTerminal { return true }
                        shared.hanging = gate
                        return false
                    }
                    if ended { gate.resume() }
                }
            } onCancel: {
                // Like the real tunnel: cancelling start() asks the engine to stop and returns at once.
                self.requestStop()
            }
            throw .cancelled
        case .ready(let key), .failSigningIn(_, let key):
            do {
                try await configuration.hostKeyPolicy.check(key)
            } catch {
                move(to: .failed(error))
                throw error
            }
            guard move(to: .authenticating(hostKey: key)) else { throw .cancelled }
            if case .failSigningIn(let error, _) = script {
                move(to: .failed(error))
                throw error
            }
            let port = configuration.listener?.port ?? configuration.localPort
            guard move(to: .ready(localPort: port, hostKey: key)) else { throw .cancelled }
            return port
        }
    }

    func stop() async {
        let late = shared.withLock { shared in
            shared.stopCalls += 1
            return shared.stopsLate
        }
        requestStop()
        guard late else { return }
        // Waits as a transport may, by following its states, which a caller whose task is cancelled stops doing at
        // once (the real tunnel did): whoever stops it must not count on the wait outlasting its caller's cancellation.
        for await _ in stateUpdates() {}
    }

    /// The SSH connection drops while forwarding.
    func drop(_ error: SSHError) { move(to: .failed(error)) }

    /// From now on a stop takes until `finishStopping()`, like an engine that closes its session on its own thread.
    func stopLate() { shared.withLock { $0.stopsLate = true } }

    /// Ends a late stop, noting whether the listener was still open then: nothing may free it before this.
    func finishStopping() {
        shared.withLock { $0.listenerOpenWhenStopped = configuration.listener?.isOpen }
        close()
    }

    /// Suspends until a stop was requested: by `stop()`, or by cancelling `start()`.
    func waitUntilStopRequested() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let requested = shared.withLock { shared in
                if !shared.stopRequested { shared.stopWaiters.append(waiter) }
                return shared.stopRequested
            }
            if requested { waiter.resume() }
        }
    }

    /// Suspends until the transport is in `state` (or past it, if it never gets there).
    func waitUntil(_ state: SSHTunnelState) async {
        for await current in stateUpdates() where current == state { return }
    }

    private func requestStop() {
        let (late, waiters) = shared.withLock { shared in
            shared.stopRequested = true
            defer { shared.stopWaiters.removeAll() }
            return (shared.stopsLate, shared.stopWaiters)
        }
        waiters.forEach { $0.resume() }
        if late {
            releaseStart()
        } else {
            close()
        }
    }

    private func close() {
        move(to: .closed)
        releaseStart()
    }

    /// A hanging `start()` returns (cancelled).
    private func releaseStart() {
        let gate = shared.withLock { shared in
            defer { shared.hanging = nil }
            return shared.hanging
        }
        gate?.resume()
    }

    @discardableResult
    private func move(to next: SSHTunnelState) -> Bool {
        let finished: [AsyncStream<SSHTunnelState>.Continuation]? = shared.withLock { shared in
            guard shared.state.canTransition(to: next) else { return nil }
            shared.state = next
            for subscriber in shared.subscribers.values { subscriber.yield(next) }
            guard next.isTerminal else { return [] }
            defer { shared.subscribers.removeAll() }
            return Array(shared.subscribers.values)
        }
        finished?.forEach { $0.finish() }
        return finished != nil
    }
}

/// Makes a `FakeSSHTransport` per script entry, in order, and keeps every one made. Out of scripts, transports fail
/// to connect.
final class FakeTransports: Sendable {
    private struct State {
        var scripts: [FakeSSHTransport.Script]
        var made: [FakeSSHTransport] = []
        var waiters: [(count: Int, waiter: CheckedContinuation<Void, Never>)] = []
    }

    private let state: Mutex<State>

    init(_ scripts: [FakeSSHTransport.Script]) {
        state = Mutex(State(scripts: scripts))
    }

    var made: [FakeSSHTransport] { state.withLock { $0.made } }

    func make(_ configuration: SSHTunnelConfiguration) -> any SSHTransport {
        let (transport, ready) = state.withLock { state in
            let script =
                state.scripts.isEmpty
                ? .failConnecting(.connectionRefused(host: configuration.host, port: configuration.port))
                : state.scripts.removeFirst()
            let transport = FakeSSHTransport(configuration: configuration, script: script)
            state.made.append(transport)
            let count = state.made.count
            defer { state.waiters.removeAll { $0.count <= count } }
            return (transport, state.waiters.filter { $0.count <= count }.map(\.waiter))
        }
        ready.forEach { $0.resume() }
        return transport
    }

    /// Suspends until `count` transports exist.
    func waitForTransports(_ count: Int) async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let enough = state.withLock { state in
                if state.made.count < count { state.waiters.append((count, waiter)) }
                return state.made.count >= count
            }
            if enough { waiter.resume() }
        }
    }
}
