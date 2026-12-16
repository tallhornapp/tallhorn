import Foundation
import Synchronization
import os

/// The lifecycle of one `SSHTunnel`: `idle → connecting → authenticating → ready → closed`, with `failed` reachable
/// from every non-terminal state. `failed` and `closed` are terminal: a tunnel is never reused, start a new one.
public enum SSHTunnelState: Sendable, Hashable {
    case idle
    /// Resolving, connecting over TCP and doing the SSH handshake.
    case connecting
    /// The host key was accepted; credentials are being checked.
    case authenticating(hostKey: SSHHostKey)
    /// Forwarding `127.0.0.1:localPort` to the target through the server.
    case ready(localPort: Int, hostKey: SSHHostKey)
    case failed(SSHError)
    /// Stopped on request.
    case closed

    public var isTerminal: Bool {
        switch self {
        case .failed, .closed: true
        default: false
        }
    }

    /// The local port, once forwarding.
    public var localPort: Int? {
        if case .ready(let port, _) = self { port } else { nil }
    }

    /// Whether moving from `self` to `next` is a legal step.
    public func canTransition(to next: SSHTunnelState) -> Bool {
        switch (self, next) {
        case (.idle, .connecting), (.connecting, .authenticating), (.authenticating, .ready): true
        case (.idle, .closed): true
        case (.connecting, .failed), (.authenticating, .failed), (.ready, .failed): true
        case (.connecting, .closed), (.authenticating, .closed), (.ready, .closed): true
        default: false
        }
    }
}

/// Holds the current state and fans every change out to any number of `AsyncStream` subscribers.
final class SSHStateBroadcaster: Sendable {
    private struct Storage {
        var state: SSHTunnelState = .idle
        var subscribers: [UUID: AsyncStream<SSHTunnelState>.Continuation] = [:]
        var waitingForEnd: [CheckedContinuation<Void, Never>] = []
    }

    private let storage = Mutex(Storage())
    private static let logger = Logger(subsystem: "com.suite.ssh", category: "tunnel")

    var state: SSHTunnelState { storage.withLock { $0.state } }

    /// Applies `next` if it is a legal transition. Returns whether it was applied.
    ///
    /// Values are yielded under the lock so every subscriber sees transitions in order; `finish()` runs outside it
    /// because it synchronously calls `onTermination`, which takes the lock again.
    @discardableResult
    func update(_ next: SSHTunnelState) -> Bool {
        typealias Ended = (
            streams: [AsyncStream<SSHTunnelState>.Continuation], waiters: [CheckedContinuation<Void, Never>]
        )
        let ended: Ended? = storage.withLock { storage in
            guard storage.state.canTransition(to: next) else { return nil }
            storage.state = next
            for continuation in storage.subscribers.values { continuation.yield(next) }
            guard next.isTerminal else { return ([], []) }
            defer {
                storage.subscribers.removeAll()
                storage.waitingForEnd.removeAll()
            }
            return (Array(storage.subscribers.values), storage.waitingForEnd)
        }
        guard let ended else {
            Self.logger.debug("ignored SSH tunnel transition to \(String(describing: next), privacy: .private)")
            return false
        }
        for continuation in ended.streams { continuation.finish() }
        for waiter in ended.waiters { waiter.resume() }
        return true
    }

    /// Returns once the state is terminal. Unlike following `stream()`, the wait isn't cut short when the calling
    /// task is cancelled: a caller that frees what the tunnel uses once it returns must not do so while it still runs.
    func waitUntilTerminal() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let ended = storage.withLock { storage in
                if !storage.state.isTerminal { storage.waitingForEnd.append(waiter) }
                return storage.state.isTerminal
            }
            if ended { waiter.resume() }
        }
    }

    /// A stream that starts with the current state and ends after a terminal state.
    func stream() -> AsyncStream<SSHTunnelState> {
        let (stream, continuation) = AsyncStream<SSHTunnelState>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            _ = self?.storage.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        let isTerminal = storage.withLock { storage in
            continuation.yield(storage.state)
            if !storage.state.isTerminal { storage.subscribers[id] = continuation }
            return storage.state.isTerminal
        }
        if isTerminal { continuation.finish() }
        return stream
    }
}
