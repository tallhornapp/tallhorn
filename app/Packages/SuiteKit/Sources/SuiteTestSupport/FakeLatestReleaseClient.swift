import Foundation
import SuiteUpdates
import Synchronization

/// A `LatestReleaseClient` that answers from a script: the first call gets the first result, and so on. A call past
/// the script's end throws `.unreachable`, so a test that expects no more calls checks `callCount`.
public final class FakeLatestReleaseClient: LatestReleaseClient {
    private typealias Answer = Result<LatestRelease, UpdateCheckError>

    private struct Held {
        let id: UUID
        let answer: Answer
        let continuation: CheckedContinuation<Answer, Never>
    }

    private struct State {
        var script: [Answer]
        var callCount = 0
        var isSuspended = false
        var held: [Held] = []
        var cancelledBeforeSuspending: Set<UUID> = []
    }

    private let state: Mutex<State>

    public init(_ results: [Result<LatestRelease, UpdateCheckError>] = []) { state = Mutex(State(script: results)) }

    /// Calls made so far, cancelled ones included. While suspended, a counted call is already held, so a test can
    /// wait for the count and then resume or cancel.
    public var callCount: Int { state.withLock { $0.callCount } }

    /// Holds the answer of every call from now on, until `resume()`.
    public func suspend() { state.withLock { $0.isSuspended = true } }

    /// Gives the held calls their answers, in the order they were made, and stops holding.
    public func resume() {
        let held = state.withLock { state -> [Held] in
            state.isSuspended = false
            defer { state.held = [] }
            return state.held
        }
        for call in held { call.continuation.resume(returning: call.answer) }
    }

    public func latest() async throws(UpdateCheckError) -> LatestRelease {
        let id = UUID()
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
                let immediate = state.withLock { state -> Answer? in
                    let answer =
                        state.callCount < state.script.count ? state.script[state.callCount] : .failure(.unreachable)
                    state.callCount += 1
                    if state.cancelledBeforeSuspending.remove(id) != nil { return .failure(.cancelled) }
                    guard state.isSuspended else { return answer }
                    state.held.append(Held(id: id, answer: answer, continuation: continuation))
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let call = state.withLock { state -> Held? in
                if let index = state.held.firstIndex(where: { $0.id == id }) { return state.held.remove(at: index) }
                state.cancelledBeforeSuspending.insert(id)
                return nil
            }
            call?.continuation.resume(returning: .failure(.cancelled))
        }
        return try answer.get()
    }
}
