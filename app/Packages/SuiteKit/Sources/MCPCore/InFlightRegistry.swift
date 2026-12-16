import Foundation
import MCPWire
import Synchronization

/// Requests currently being handled, so `notifications/cancelled` (or a transport disconnect)
/// can cancel the Task that serves them.
public final class InFlightRegistry: Sendable {
    /// Who sent a request that has no session. A transport that serves one request at a time per connection (HTTP)
    /// delivers that client's cancel on another connection, and this is how the cancel still finds it.
    public struct Sender: Sendable, Hashable {
        /// The transport and credential (`ConnectionContext.credentialScope`).
        public var credential: String
        /// The client's self-reported name and version, as `ApprovalLedger` tells stateless clients apart; nil when it
        /// gave none. No proof of anything: it only keeps an honest client's cancel off another client's request.
        public var client: String?

        public init(credential: String, client: String?) {
            self.credential = credential
            self.client = client
        }
    }

    private struct Key: Hashable {
        var scope: String
        var id: JSONRPCID
    }

    private struct Entry {
        var cancel: @Sendable () -> Void
        var cancelled = false
        /// The request has started changing something (`startChange`).
        var changing = false
        var sender: Sender?
    }

    private let entries = Mutex<[Key: Entry]>([:])

    public init() {}

    /// Registers a request. Returns `false` when the same id is already in flight in `scope`.
    /// - Parameter sender: who sent a request without a session, so a cancel from another connection can match it.
    public func begin(
        scope: String, id: JSONRPCID, sender: Sender? = nil, cancel: @escaping @Sendable () -> Void
    ) -> Bool {
        entries.withLock { entries in
            let key = Key(scope: scope, id: id)
            guard entries[key] == nil else { return false }
            entries[key] = Entry(cancel: cancel, sender: sender)
            return true
        }
    }

    /// Cancels a request in its own scope (its session or connection), even one that has started changing something.
    /// Returns whether it was in flight.
    @discardableResult
    public func cancel(scope: String, id: JSONRPCID) -> Bool {
        let action: (@Sendable () -> Void)? = entries.withLock { entries in
            let key = Key(scope: scope, id: id)
            guard entries[key] != nil else { return nil }
            entries[key]?.cancelled = true
            return entries[key]?.cancel
        }
        action?()
        return action != nil
    }

    /// Notes that a request is about to change something (a write), so a cancel from another connection leaves it to
    /// finish rather than stopping it half done. Returns `false` when the request was cancelled first: the caller must
    /// then not start.
    public func startChange(scope: String, id: JSONRPCID) -> Bool {
        entries.withLock { entries in
            let key = Key(scope: scope, id: id)
            guard let entry = entries[key] else { return true }
            guard !entry.cancelled else { return false }
            entries[key]?.changing = true
            return true
        }
    }

    /// Cancels the request with `id` that `sender` sent, on whichever connection. It must be the only request in
    /// flight under that credential with that id and the same client name and version (or, like the cancel, none),
    /// and it must not have started changing anything. Such a cancel proves nothing about who sent it, so it never
    /// stops another client's request when it can tell them apart, and never leaves a write half done. Returns
    /// whether it cancelled a request.
    @discardableResult
    public func cancel(id: JSONRPCID, sentBy sender: Sender) -> Bool {
        let action: (@Sendable () -> Void)? = entries.withLock { entries in
            let matches = entries.filter { $0.key.id == id && $0.value.sender == sender }
            guard matches.count == 1, let (key, entry) = matches.first, !entry.changing else { return nil }
            entries[key]?.cancelled = true
            return entry.cancel
        }
        action?()
        return action != nil
    }

    /// Removes a finished request. Returns whether it had been cancelled.
    @discardableResult
    public func end(scope: String, id: JSONRPCID) -> Bool {
        entries.withLock { $0.removeValue(forKey: Key(scope: scope, id: id))?.cancelled ?? false }
    }

    /// Cancels everything (server shutdown).
    public func cancelAll() {
        let actions = entries.withLock { entries in
            for key in entries.keys { entries[key]?.cancelled = true }
            return entries.values.map(\.cancel)
        }
        actions.forEach { $0() }
    }

    public var count: Int { entries.withLock { $0.count } }
}
