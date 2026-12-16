import BisonDomain
import Foundation
import SuiteCore
import Synchronization

/// An `SSHTunnelOpener` for feature-model tests (CONN-16): reports the steps a real tunnel would, asks about the host
/// key it's told to present when none is trusted for the server, fails when told to, and keeps every session it opened
/// so the test can drop, restart or end them.
public final class FakeSSHTunnelOpener: SSHTunnelOpener {
    /// One `open`, as the fake saw it (secrets included: test data only).
    public struct Request: Sendable, Equatable {
        public var settings: SSHSettings
        public var secret: String?
        public var target: SSHForwarding.Target

        public init(settings: SSHSettings, secret: String?, target: SSHForwarding.Target) {
            self.settings = settings
            self.secret = secret
            self.target = target
        }
    }

    private struct State {
        var requests: [Request] = []
        var sessions: [FakeSSHTunnelSession] = []
        var presentedKey: SSHHostKeyRecord?
        var failure: (step: ConnectionTestStep.Kind, problem: Problem)?
        var hold = false
        var gate = Gate.open
        var holding: [ResumeOnce] = []
        var nextPort = 41_000
    }

    /// The held `open`: waiting, or released before it got to wait (by `release()` or by its task's cancellation),
    /// which then doesn't wait at all.
    private enum Gate {
        case open
        case armed
        case waiting(CheckedContinuation<Void, Never>)
        case released
    }

    private let state = Mutex(State())

    public init() {}

    public var requests: [Request] { state.withLock { $0.requests } }
    public var sessions: [FakeSSHTunnelSession] { state.withLock { $0.sessions } }

    /// The key every server presents (by default `key(host:port:)` for the server); one not trusted for the server is
    /// asked about first, and one other than the trusted key fails closed.
    public func presentKey(_ key: SSHHostKeyRecord?) { state.withLock { $0.presentedKey = key } }

    /// Makes the next `open` fail at `step` with `problem` (nil: stop).
    public func fail(at step: ConnectionTestStep.Kind, with problem: Problem?) {
        state.withLock { $0.failure = problem.map { (step, $0) } }
    }

    /// Makes the next `open` wait (after recording its request and reporting the server step running) until
    /// `release()`, or its task is cancelled (it then fails as cancelled).
    public func holdNextOpen() {
        state.withLock { state in
            state.hold = true
            state.gate = .armed
        }
    }

    /// Whether an `open` is waiting at the hold.
    public var isHolding: Bool {
        state.withLock { state in
            if case .waiting = state.gate { true } else { false }
        }
    }

    /// Waits until an `open` is held, or the hold was released before one got there (no spinning: it's resumed as
    /// either happens, or when the waiting test is cancelled).
    public func waitUntilHolding() async {
        let waiter = ResumeOnce()
        let held = state.withLock { state -> Bool in
            if case .waiting = state.gate { return true }
            state.holding.append(waiter)
            return false
        }
        if !held { await waiter.suspend() }
    }

    /// Lets a held `open` go on, or the next one not wait if it hasn't got there yet.
    public func release() {
        let (waiting, holding) = state.withLock { state -> (CheckedContinuation<Void, Never>?, [ResumeOnce]) in
            switch state.gate {
            case .waiting(let continuation):
                state.gate = .released
                return (continuation, [])
            case .armed:
                state.gate = .released
                defer { state.holding.removeAll() }
                return (nil, state.holding)
            case .open, .released:
                return (nil, [])
            }
        }
        waiting?.resume()
        for waiter in holding { waiter.resume() }
    }

    /// The held part of `open`: returns once released, at once if it already was (a cancellation before it got here).
    private func waitAtHold() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (proceed, holding) = state.withLock { state -> (Bool, [ResumeOnce]) in
                    guard case .armed = state.gate else { return (true, []) }
                    state.gate = .waiting(continuation)
                    defer { state.holding.removeAll() }
                    return (false, state.holding)
                }
                for waiter in holding { waiter.resume() }
                if proceed { continuation.resume() }
            }
        } onCancel: {
            self.release()
        }
    }

    public static func key(host: String, port: Int) -> SSHHostKeyRecord {
        SSHHostKeyRecord(
            host: host, port: port, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:fakeFakeFakeFakeFakeFakeFakeFakeFakeFakeFak")
    }

    public func open(_ request: SSHTunnelRequest, report: @escaping @Sendable (ConnectionTestStep) -> Void)
        async throws -> any SSHTunnelSession
    {
        let settings = request.settings
        let (hold, presented, failure) = state.withLock { state in
            state.requests.append(Request(settings: settings, secret: request.secret, target: request.target))
            defer {
                state.hold = false
                state.failure = nil
            }
            return (state.hold, state.presentedKey, state.failure)
        }
        report(ConnectionTestStep(.sshServer, .running))
        if hold {
            await waitAtHold()
            try Task.checkCancellation()
        }
        let port = settings.port ?? SSHSettings.defaultPort
        let key = presented ?? Self.key(host: settings.host, port: port)
        func fail(_ step: ConnectionTestStep.Kind, _ problem: Problem) throws -> Never {
            report(ConnectionTestStep(step, .failed(problem)))
            ConnectionTestStep.notReached(after: step).forEach(report)
            throw problem
        }
        if let failure, failure.step == .sshServer { try fail(.sshServer, failure.problem) }
        report(ConnectionTestStep(.sshServer, .passed("\(settings.host):\(port)")))
        if let trusted = settings.trustedHostKey, trusted.isFor(host: key.host, port: key.port) {
            if trusted.fingerprint != key.fingerprint {
                try fail(
                    .sshHostKey,
                    Problem(title: "SSH host key has changed", message: "The server's key isn't the trusted one."))
            }
        } else {
            report(ConnectionTestStep(.sshHostKey, .running))
            guard await request.trust(key) else {
                try fail(.sshHostKey, Problem(title: "SSH host key not trusted", message: "The key was declined."))
            }
        }
        try Task.checkCancellation()
        report(ConnectionTestStep(.sshHostKey, .passed("\(key.keyType) \(key.fingerprint)")))
        if let failure, failure.step != .sshServer { try fail(failure.step, failure.problem) }
        report(ConnectionTestStep(.sshSignIn, .passed("Signed in as \(settings.username)")))
        let session = state.withLock { state in
            defer { state.nextPort += 1 }
            let session = FakeSSHTunnelSession(localPort: state.nextPort, hostKey: key)
            state.sessions.append(session)
            return session
        }
        report(ConnectionTestStep(.sshTunnel, .passed("127.0.0.1:\(session.localPort)")))
        return session
    }
}

/// A tunnel the test drives: its status is whatever the test sets, and stopping it is recorded.
public final class FakeSSHTunnelSession: SSHTunnelSession {
    public let localPort: Int
    public let hostKey: SSHHostKeyRecord

    private struct State {
        var status = SSHTunnelStatus.up
        var subscribers: [UUID: AsyncStream<SSHTunnelStatus>.Continuation] = [:]
        /// Calls to `stop()`.
        var stops = 0
        /// The one stop every `stop()` waits for, once started.
        var stopping: Task<Void, Never>?
        var isStopped = false
        var onStop: (@Sendable () -> Void)?
        var holdsStop = false
        var stopGate: CheckedContinuation<Void, Never>?
        var stopReleased = false
        var heldWaiters: [ResumeOnce] = []
        var stoppedWaiters: [ResumeOnce] = []
    }

    private let state = Mutex(State())

    init(localPort: Int, hostKey: SSHHostKeyRecord) {
        self.localPort = localPort
        self.hostKey = hostKey
    }

    /// How many times `stop()` was called (they all wait for the one stop).
    public var stops: Int { state.withLock { $0.stops } }
    /// Whether the one stop has finished: the port is free.
    public var isStopped: Bool { state.withLock { $0.isStopped } }

    /// Runs as the tunnel stops: to see what was already closed by then.
    public func whenStopped(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.onStop = body } }

    /// Makes stopping wait for `releaseStop()`, as a real tunnel waits for its engine: every `stop()` waits with it,
    /// cancelled callers too.
    public func holdStop() { state.withLock { $0.holdsStop = true } }

    public func releaseStop() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.stopReleased = true
            defer { state.stopGate = nil }
            return state.stopGate
        }
        gate?.resume()
    }

    /// Waits until the tunnel has stopped (resumed as it does, or when the waiting test is cancelled; never spinning).
    public func waitUntilStopped() async {
        let waiter = ResumeOnce()
        let stopped = state.withLock { state -> Bool in
            if state.isStopped { return true }
            state.stoppedWaiters.append(waiter)
            return false
        }
        if !stopped { await waiter.suspend() }
    }

    /// The tunnel drops, restarts or gives up.
    public func set(_ status: SSHTunnelStatus) {
        let subscribers = state.withLock { state in
            state.status = status
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.yield(status) }
    }

    public func statusUpdates() -> AsyncStream<SSHTunnelStatus> {
        let (stream, continuation) = AsyncStream<SSHTunnelStatus>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        let stopped = state.withLock { state in
            continuation.yield(state.status)
            if state.stopping == nil { state.subscribers[id] = continuation }
            return state.stopping != nil
        }
        if stopped { continuation.finish() }
        return stream
    }

    /// As `SSHTunnelSession` requires: waits until the tunnel has stopped, even when the calling task is cancelled
    /// (awaiting the stop's own task isn't cut short by the caller's cancellation), and concurrent calls all wait for
    /// the one stop.
    public func stop() async {
        let stopping = state.withLock { state -> Task<Void, Never> in
            state.stops += 1
            if let stopping = state.stopping { return stopping }
            let stopping = Task { await self.finishStopping() }
            state.stopping = stopping
            return stopping
        }
        await stopping.value
    }

    /// Waits until the stop has started and is held (`holdStop()`), so a test can check who waits with it.
    public func waitUntilStopIsHeld() async {
        let waiter = ResumeOnce()
        let held = state.withLock { state -> Bool in
            if state.stopGate != nil { return true }
            state.heldWaiters.append(waiter)
            return false
        }
        if !held { await waiter.suspend() }
    }

    private func finishStopping() async {
        let holds = state.withLock { $0.holdsStop && !$0.stopReleased }
        if holds {
            // Not cut short by anyone's cancellation: the engine it stands for finishes stopping regardless.
            await withCheckedContinuation { gate in
                let (released, waiters) = state.withLock { state -> (Bool, [ResumeOnce]) in
                    if state.stopReleased { return (true, []) }
                    state.stopGate = gate
                    defer { state.heldWaiters.removeAll() }
                    return (false, state.heldWaiters)
                }
                for waiter in waiters { waiter.resume() }
                if released { gate.resume() }
            }
        }
        let onStop = state.withLock { $0.onStop }
        onStop?()
        let (subscribers, waiters) = state.withLock { state in
            state.isStopped = true
            defer {
                state.subscribers.removeAll()
                state.stoppedWaiters.removeAll()
            }
            return (Array(state.subscribers.values), state.stoppedWaiters)
        }
        for subscriber in subscribers { subscriber.finish() }
        for waiter in waiters { waiter.resume() }
    }
}
