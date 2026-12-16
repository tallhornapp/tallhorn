import BisonDomain
import Foundation
import Observation
import SuiteCore

/// A write waiting for the user's confirmation (ConfirmationPolicy said confirm or typed-confirm).
public struct PendingWrite: Identifiable {
    public let id = UUID()
    public let summary: ConfirmationSummary
    /// The text the user must type (collection or database name) for destructive production writes; nil = a
    /// plain "Delete"/"Save" button is enough.
    public let requiredTyping: String?
    let perform: () async throws -> Void
    /// Called when the user declines (scripts use it to stop waiting).
    var onCancel: (() -> Void)?
}

/// Routes every UI write through `ConfirmationPolicy` (one place for policy, shared with agents): runs it, holds it
/// for confirmation, or refuses it with the reason.
@Observable
public final class WriteGate {
    public private(set) var pending: PendingWrite?
    /// Why the last write was refused or failed.
    public var problem: Problem?
    public private(set) var isWriting = false

    private let policy: ConfirmationPolicy
    private let connection: ConnectionSafetyFlags

    public init(connection: ConnectionSafetyFlags, policy: ConfirmationPolicy = ConfirmationPolicy()) {
        self.connection = connection
        self.policy = policy
    }

    /// Decides about `operation`; `perform` runs now (allow), after `confirm()` (confirm), or never (deny).
    /// Returns true when it ran now and succeeded.
    @discardableResult
    public func request(
        _ operation: DatabaseOperation, affectedCount: Int64? = nil, perform: @escaping () async throws -> Void
    ) async -> Bool {
        problem = nil
        switch policy.decide(operation, connection: connection, actor: .user, affectedCount: affectedCount) {
        case .allow:
            return await run(perform)
        case .confirm(let summary):
            hold(PendingWrite(summary: summary, requiredTyping: nil, perform: perform))
        case .typedConfirm(let summary, let typing):
            hold(PendingWrite(summary: summary, requiredTyping: typing, perform: perform))
        case .deny(let denial):
            problem = Problem(
                title: String(localized: "writeGate.bisonWontRunThis", defaultValue: "Tallhorn won't run this"),
                message: denial.message,
                details: denial.findings.map(\.message).joined(separator: "\n"))
        }
        return false
    }

    /// For writes that run elsewhere (Query Builder scripts): returns once `operation` may run — at once when the
    /// policy allows it, or after the user confirms — and throws `WriteDeclined` when refused, declined or cancelled.
    /// `alwaysAsk` asks even when the policy would allow it (a script's first write to a collection).
    public func approve(_ operation: DatabaseOperation, affectedCount: Int64? = nil, alwaysAsk: Bool = false)
        async throws(WriteDeclined)
    {
        problem = nil
        let decision = policy.decide(operation, connection: connection, actor: .user, affectedCount: affectedCount)
        let summary: ConfirmationSummary
        let typing: String?
        switch decision {
        case .allow:
            guard alwaysAsk else { return }
            summary = policy.summary(
                for: operation, connection: connection, actor: .user, affectedCount: affectedCount)
            typing = nil
        case .confirm(let decided):
            summary = decided
            typing = nil
        case .typedConfirm(let decided, let required):
            summary = decided
            typing = required
        case .deny(let denial):
            throw WriteDeclined(message: denial.message)
        }
        let approved = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                var write = PendingWrite(
                    summary: summary, requiredTyping: typing, perform: { continuation.resume(returning: true) })
                write.onCancel = { continuation.resume(returning: false) }
                hold(write)
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
        guard approved else { throw WriteDeclined(message: WriteDeclined.declinedMessage, wasCancelled: true) }
    }

    /// Runs the pending write. With a required typing, `typed` must match it exactly. `id` is the write the
    /// confirmation showed: when another write has taken its place since, nothing runs.
    @discardableResult
    public func confirm(_ id: PendingWrite.ID? = nil, typed: String? = nil) async -> Bool {
        guard let pending, id == nil || pending.id == id else { return false }
        if let required = pending.requiredTyping, typed != required { return false }
        self.pending = nil
        return await run(pending.perform)
    }

    public func cancel() {
        let declined = pending
        pending = nil
        declined?.onCancel?()
    }

    /// Holds `write` for confirmation. A write already waiting is declined, never left to run when the user confirms
    /// what's now shown.
    private func hold(_ write: PendingWrite) {
        let replaced = pending
        pending = write
        replaced?.onCancel?()
    }

    private func run(_ perform: () async throws -> Void) async -> Bool {
        isWriting = true
        defer { isWriting = false }
        do {
            try await perform()
            return true
        } catch {
            problem = Problem.unexpected(error)
            return false
        }
    }
}

/// Why a write didn't happen: the policy refused it or the user declined it.
public struct WriteDeclined: Error, Hashable, Sendable {
    public var message: String

    /// The user declined or the run was cancelled (rather than the policy refusing it).
    public var wasCancelled: Bool

    public init(message: String, wasCancelled: Bool = false) {
        self.message = message
        self.wasCancelled = wasCancelled
    }

    static var declinedMessage: String {
        String(localized: "writeGate.declined", defaultValue: "The write was cancelled, so the script stopped.")
    }
}
