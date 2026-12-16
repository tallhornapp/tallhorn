import Observation
import Synchronization

/// Waits until `condition` holds, checking it again each time something it reads changes (Observation): no spinning,
/// so a test waiting on the main actor never starves the work it waits for.
///
/// Only for conditions on `@Observable` state, read on every path through the condition: one that reads nothing
/// observable (say, `fake.count == 2 && model.isDone` while the count is 1) is never checked again. Give the test a
/// time limit: cancelling the test (as its time limit does) ends the wait by throwing `CancellationError`, so the test
/// stops there and fails, instead of going on to a step that can't finish (an unanswered question, say) and hanging
/// the run.
@MainActor
public func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
    while !condition() {
        try Task.checkCancellation()
        let changed = ResumeOnce()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                changed.wait(continuation)
                withObservationTracking {
                    _ = condition()
                } onChange: {
                    changed.resume()
                }
            }
        } onCancel: {
            changed.resume()
        }
    }
}

/// A wait for a fake's event, resumed once: by the event, or by the waiting task's cancellation (which can come before
/// the wait starts), so a test's time limit ends it instead of hanging the run.
public final class ResumeOnce: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Never>?
        var resumed = false
    }

    private let state = Mutex(State())

    public init() {}

    public func wait(_ continuation: CheckedContinuation<Void, Never>) {
        let resumed = state.withLock { state -> Bool in
            guard !state.resumed else { return true }
            state.continuation = continuation
            return false
        }
        if resumed { continuation.resume() }
    }

    public func resume() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.resumed else { return nil }
            state.resumed = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }

    /// Suspends until resumed, or until the calling task is cancelled.
    public func suspend() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { wait($0) }
        } onCancel: {
            resume()
        }
    }
}

/// Waits while `condition` holds, for state Observation can't watch (a fake's held call, a counter): other work gets
/// a turn between checks, and cancelling the test (as its time limit does) ends the wait by throwing. A bare
/// `while … { await Task.yield() }` ignores cancellation, so a test that timed out spun on and hung the whole run.
public func waitWhile(_ condition: () -> Bool) async throws {
    while condition() {
        try Task.checkCancellation()
        await Task.yield()
    }
}
