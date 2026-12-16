import Foundation
import Synchronization
import os

/// The user's answer to a confirmation prompt.
public enum ConfirmationAnswer: Sendable, Hashable {
    case allowOnce
    /// Allow, and keep allowing this client in the request's grant scope for a while.
    case allowFor(Duration)
    /// Allow, and keep allowing this client in the request's grant scope for its session.
    case allowForSession
    case deny
}

/// How a confirmation ended. Only `.approved` lets the call proceed.
public enum ConfirmationOutcome: Sendable, Hashable {
    case approved(ConfirmationAnswer)
    case rejected
    case timedOut
    case cancelled
}

/// A prompt showing or waiting its turn, as the app lists it ("Waiting for Approval").
public struct PendingConfirmation: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let request: ConfirmationRequest
    public let principal: Principal
    /// When the first request for this prompt arrived.
    public let since: Date
}

/// Shows a confirmation to the user (a native panel, a notification…).
///
/// The broker calls it one request at a time. When the broker stops waiting (timeout, the
/// caller went away) it cancels the calling Task; the presenter should then dismiss its UI.
/// Whatever it returns afterwards is ignored.
public protocol ConfirmationPresenter: Sendable {
    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer
}

/// Resumes a continuation exactly once, whichever side gets there first.
private final class OneShot<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = Mutex(continuation)
    }

    @discardableResult
    func resume(_ value: Value) -> Bool {
        guard let continuation = continuation.withLock({ $0.take() }) else { return false }
        continuation.resume(returning: value)
        return true
    }
}

/// Serializes confirmations and makes them fail closed.
///
/// - One prompt at a time; others queue in arrival order.
/// - Identical pending requests from the same principal share one prompt and one answer.
/// - No answer within `timeout` (measured on the injected clock from when the prompt is shown)
///   is `.timedOut`. Anything other than an explicit allow is not an approval.
/// - A caller whose Task is cancelled gets `.cancelled`; when no caller is left waiting, the prompt
///   is withdrawn. Answers that arrive after the outcome is settled are ignored.
public actor ConfirmationBroker<C: Clock> where C.Duration == Duration {
    public let timeout: Duration
    private let presenter: any ConfirmationPresenter
    private let clock: C
    private let logger = Logger(subsystem: "com.suite.mcp", category: "confirmation")

    private struct Pending {
        let id = UUID()
        var request: ConfirmationRequest
        var principal: Principal
        var since: Date
        var waiters: [UUID: CheckedContinuation<ConfirmationOutcome, Never>] = [:]
    }

    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var presentingKey: String?
    private var withdrawCurrent: (@Sendable () -> Void)?
    private let now: @Sendable () -> Date
    private let onPendingChange: (@Sendable ([PendingConfirmation]) -> Void)?

    /// - Parameters:
    ///   - now: stamps `PendingConfirmation.since`.
    ///   - onPendingChange: called on the broker with every prompt showing or queued, in order, whenever that list
    ///     changes, so the app can show what waits for the user (not only the prompt on screen).
    public init(
        presenter: any ConfirmationPresenter, clock: C, timeout: Duration = .seconds(120),
        now: @escaping @Sendable () -> Date = { Date() },
        onPendingChange: (@Sendable ([PendingConfirmation]) -> Void)? = nil
    ) {
        self.presenter = presenter
        self.clock = clock
        self.timeout = timeout
        self.now = now
        self.onPendingChange = onPendingChange
    }

    /// Every prompt showing or waiting its turn, the one on screen first.
    public var pendingConfirmations: [PendingConfirmation] {
        ([presentingKey].compactMap { $0 } + queue).compactMap { key in
            pending[key].map {
                PendingConfirmation(id: $0.id, request: $0.request, principal: $0.principal, since: $0.since)
            }
        }
    }

    private func publishPending() {
        onPendingChange?(pendingConfirmations)
    }

    /// Asks the user, waiting behind any prompt already showing.
    ///
    /// `refused` is checked on the broker as the request is queued: when it's true (the principal was locked out),
    /// nothing is shown and the answer is `.cancelled`. Checked there, a lockout can't slip in between the caller's
    /// own check and the queueing, where `withdrawAll` would find nothing yet to withdraw.
    public func confirm(
        _ request: ConfirmationRequest, principal: Principal, refused: @escaping @Sendable () -> Bool = { false }
    ) async -> ConfirmationOutcome {
        let key = principal.key + "\u{1E}" + (request.coalescingKey ?? UUID().uuidString)
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !refused() else { return continuation.resume(returning: .cancelled) }
                enqueue(
                    key: key, waiterID: waiterID, request: request, principal: principal, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, waiterID: waiterID) }
        }
    }

    /// Number of distinct prompts showing or queued.
    public var pendingCount: Int { pending.count }

    /// Whether a prompt is on screen.
    public var isPresenting: Bool { presentingKey != nil }

    private func enqueue(
        key: String, waiterID: UUID, request: ConfirmationRequest, principal: Principal,
        continuation: CheckedContinuation<ConfirmationOutcome, Never>
    ) {
        let isNew = pending[key] == nil
        if isNew {
            pending[key] = Pending(request: request, principal: principal, since: now())
            queue.append(key)
        }
        pending[key]?.waiters[waiterID] = continuation
        presentNextIfIdle()
        if isNew { publishPending() }
    }

    /// Withdraws every prompt `principalKey` is waiting on, the one on screen and queued ones: each of its callers
    /// gets `.cancelled`, and other principals' prompts keep their place. For a principal that's been locked out, whose
    /// queued requests shouldn't keep asking the user.
    public func withdrawAll(principalKey: String) {
        var changed = false
        for key in Array(pending.keys) where pending[key]?.principal.key == principalKey {
            if presentingKey == key, let withdrawCurrent {
                // `present` settles it as cancelled and moves on to the next prompt.
                withdrawCurrent()
            } else {
                // Queued, or about to be shown (`present` then finds it gone and shows the next one instead).
                let waiters = pending.removeValue(forKey: key)?.waiters.values.map { $0 } ?? []
                queue.removeAll { $0 == key }
                waiters.forEach { $0.resume(returning: .cancelled) }
                changed = true
            }
        }
        if changed { publishPending() }
    }

    private func cancelWaiter(key: String, waiterID: UUID) {
        // The waiter is always registered before this runs: `confirm` registers it synchronously on
        // the actor, and this hop needs the actor. A missing waiter was already answered.
        guard let continuation = pending[key]?.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: .cancelled)
        guard pending[key]?.waiters.isEmpty == true else { return }
        if presentingKey == key {
            withdrawCurrent?()
        } else {
            pending[key] = nil
            queue.removeAll { $0 == key }
            publishPending()
        }
    }

    private func presentNextIfIdle() {
        guard presentingKey == nil, !queue.isEmpty else { return }
        let key = queue.removeFirst()
        guard let entry = pending[key] else { return presentNextIfIdle() }
        presentingKey = key
        Task { await self.present(key: key, entry: entry) }
    }

    private func present(key: String, entry: Pending) async {
        // Withdrawn, or its last caller gone, between being picked and this task starting: nobody waits for an answer,
        // so it isn't shown.
        guard pending[key]?.waiters.isEmpty == false else {
            pending[key] = nil
            presentingKey = nil
            presentNextIfIdle()
            publishPending()
            return
        }
        let presenter = self.presenter
        let clock = self.clock
        let timeout = self.timeout
        var tasks: [Task<Void, Never>] = []
        let outcome: ConfirmationOutcome = await withCheckedContinuation { continuation in
            let once = OneShot(continuation)
            withdrawCurrent = { once.resume(.cancelled) }
            tasks.append(
                Task {
                    let answer = await presenter.present(entry.request, principal: entry.principal)
                    once.resume(answer == .deny ? .rejected : .approved(answer))
                })
            tasks.append(
                Task {
                    do {
                        try await clock.sleep(for: timeout)
                        once.resume(.timedOut)
                    } catch {
                        // Cancelled because the prompt was answered first.
                    }
                })
        }
        tasks.forEach { $0.cancel() }
        withdrawCurrent = nil
        logger.info("confirmation settled: \(String(describing: outcome), privacy: .public)")
        let waiters = pending.removeValue(forKey: key)?.waiters.values.map { $0 } ?? []
        for waiter in waiters { waiter.resume(returning: outcome) }
        presentingKey = nil
        presentNextIfIdle()
        publishPending()
    }
}
