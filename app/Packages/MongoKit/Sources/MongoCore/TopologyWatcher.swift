import CMongo
import Foundation
import Synchronization

/// Whether the deployment has a server that can take reads, as libmongoc's monitors see it. They keep checking every
/// server in the background, so this follows a server going away (and coming back) without any operation being run
/// (QA F-M18-2: the sidebar said "Connected" long after the server had stopped).
final class TopologyWatcher: Sendable {
    private struct State {
        var isReachable = true
        var continuations: [UUID: AsyncStream<Bool>.Continuation] = [:]
        /// The pool is closing: what its stopping monitors report says nothing about the servers.
        var isFinished = false
    }

    private let state = Mutex(State())

    /// The current answer first, then each change.
    ///
    /// Registering, reading the current answer and yielding it happen under one lock, as do `update`'s change and
    /// yields: a change can't reach a new stream before its first answer (QA review D3: a `false` then a stale `true`
    /// showed a down server as reachable). `yield` never calls back into the watcher, so yielding under the lock is safe.
    func updates() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let id = UUID()
            // Set before registering: a consumer that's already gone is removed, not kept until `finish()`.
            continuation.onTermination = { [weak self] _ in
                _ = self?.state.withLock { $0.continuations.removeValue(forKey: id) }
            }
            let isFinished = state.withLock { state -> Bool in
                guard !state.isFinished else { return true }
                state.continuations[id] = continuation
                continuation.yield(state.isReachable)
                return false
            }
            if isFinished { continuation.finish() }
        }
    }

    func update(isReachable: Bool) {
        state.withLock { state in
            guard !state.isFinished, state.isReachable != isReachable else { return }
            state.isReachable = isReachable
            for continuation in state.continuations.values { continuation.yield(isReachable) }
        }
    }

    /// Ends every stream, for good: the pool is closing.
    func finish() {
        let continuations = state.withLock { state -> [AsyncStream<Bool>.Continuation] in
            state.isFinished = true
            defer { state.continuations = [:] }
            return Array(state.continuations.values)
        }
        for continuation in continuations { continuation.finish() }
    }

    /// Registers the watcher on `pool` (before its first pop, as libmongoc requires). The pool holds it until
    /// `PoolHandle.destroy()` releases it, after libmongoc's monitor threads have stopped.
    func install(on pool: OpaquePointer) -> Unmanaged<TopologyWatcher> {
        let context = Unmanaged.passRetained(self)
        let callbacks = mongoc_apm_callbacks_new()
        mongoc_apm_set_topology_changed_cb(callbacks) { event in
            guard let event, let context = mongoc_apm_topology_changed_get_context(event),
                let description = mongoc_apm_topology_changed_get_new_description(event)
            else { return }
            let watcher = Unmanaged<TopologyWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.update(isReachable: TopologyWatcher.hasReadableServer(description))
        }
        mongoc_client_pool_set_apm_callbacks(pool, callbacks, context.toOpaque())
        mongoc_apm_callbacks_destroy(callbacks)
        return context
    }

    /// Any server a read could go to: a primary, a secondary, a mongos or a standalone.
    static func hasReadableServer(_ description: OpaquePointer) -> Bool {
        guard let nearest = mongoc_read_prefs_new(MONGOC_READ_NEAREST) else { return true }
        defer { mongoc_read_prefs_destroy(nearest) }
        return mongoc_topology_description_has_readable_server(description, nearest)
    }
}
