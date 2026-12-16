import Foundation
import MCPCore
import os

/// The policy pipeline for every `tools/call`: lockout → rate limit → `PolicyEngine` →
/// grants / confirmation → tool → redaction. It records the verdict on the request so the
/// audit log can show it.
///
/// Fails closed: a denial, a rejection, a timeout or a cancelled prompt never reaches the tool.
public struct PolicyInterceptor<C: Clock>: ToolCallInterceptor where C.Duration == Duration {
    public let engine: any PolicyEngine
    public let lockout: DenialLockout<C>
    public let ledger: ApprovalLedger<C>
    public let broker: ConfirmationBroker<C>
    /// Optional overall call budget per principal (for example 120 calls a minute).
    public let callLimiter: RateLimiter<C>?
    /// Called when a principal gets locked out, so the app can show a banner.
    public let onLockout: (@Sendable (Principal) -> Void)?
    private let logger = Logger(subsystem: "com.suite.mcp", category: "policy")

    public init(
        engine: any PolicyEngine, lockout: DenialLockout<C>, ledger: ApprovalLedger<C>, broker: ConfirmationBroker<C>,
        callLimiter: RateLimiter<C>? = nil, onLockout: (@Sendable (Principal) -> Void)? = nil
    ) {
        self.engine = engine
        self.lockout = lockout
        self.ledger = ledger
        self.broker = broker
        self.callLimiter = callLimiter
        self.onLockout = onLockout
    }

    public func intercept(
        _ call: ToolCall, context: ToolContext,
        proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult {
        let principal = Principal(context: context)
        if let lockedOut = lockedOut(principal, context: context) { return lockedOut }
        if let callLimiter, !callLimiter.tryAcquire(principal.key) {
            return await deny(
                .limitExceeded, "Too many requests. Slow down and try again in a minute.",
                verdict: .deniedByPolicy, principal: principal, context: context, countsAsDenial: false)
        }
        switch await engine.decide(call, principal: principal) {
        case .deny(let code, let message):
            return await deny(code, message, verdict: .deniedByPolicy, principal: principal, context: context)
        case .allow(let redactor):
            // A lockout that started while the policy decided (which can take a count's time limit) stops it too.
            if let lockedOut = lockedOut(principal, context: context) { return lockedOut }
            return await run(call, context: context, verdict: .allowed, redactor: redactor, proceed: proceed)
        case .confirm(let request, let redactor):
            // A lockout that started while the policy decided: nothing more from this client asks the user or runs.
            if let lockedOut = lockedOut(principal, context: context) { return lockedOut }
            if ledger.isGranted(principal, scope: request.grantScope) {
                return await run(call, context: context, verdict: .confirmed, redactor: redactor, proceed: proceed)
            }
            await context.progress.report(0, message: request.waitingMessage)
            // Checked again as the prompt is queued: a lockout during the progress report (a slow client) must not
            // leave this prompt to be shown after its others were withdrawn.
            let lockout = lockout
            let key = principal.key
            switch await broker.confirm(request, principal: principal, refused: { lockout.remaining(for: key) != nil })
            {
            case .approved(let answer):
                ledger.record(answer, principal: principal, scope: request.grantScope)
                return await run(call, context: context, verdict: .confirmed, redactor: redactor, proceed: proceed)
            case .rejected:
                return await deny(
                    .userRejected, "The user denied this request.", verdict: .rejectedByUser, principal: principal,
                    context: context)
            case .timedOut:
                return await deny(
                    .timeout, "Nobody approved this request in time, so it was denied.", verdict: .timeout,
                    principal: principal, context: context)
            case .cancelled:
                // Withdrawn because the client was locked out meanwhile (MCP-24).
                if let lockedOut = lockedOut(principal, context: context) { return lockedOut }
                // The client gave up; the user didn't refuse anything.
                return await deny(
                    .cancelled, "The request was cancelled before it was approved.", verdict: .cancelled,
                    principal: principal, context: context, countsAsDenial: false)
            }
        }
    }

    /// The refusal for a principal that's locked out (it doesn't count as another denial); nil when it isn't.
    private func lockedOut(_ principal: Principal, context: ToolContext) -> ToolResult? {
        guard let remaining = lockout.remaining(for: principal.key) else { return nil }
        let minutes = max(1, Int((remaining.components.seconds + 59) / 60))
        context.annotations[PolicyVerdictKey.self] = .deniedByPolicy
        return ToolResult(
            failure: ToolFailure(
                .limitExceeded, "Too many requests from this client were denied. Try again in \(minutes) minute(s)."))
    }

    private func run(
        _ call: ToolCall, context: ToolContext, verdict: PolicyVerdict, redactor: Redactor,
        proceed: @Sendable (ToolCall, ToolContext) async -> ToolResult
    ) async -> ToolResult {
        context.annotations[PolicyVerdictKey.self] = verdict
        context.annotations[RedactorKey.self] = redactor
        return redactor.redact(await proceed(call, context), schema: call.definition.outputSchema)
    }

    private func deny(
        _ code: ToolErrorCode, _ message: String, verdict: PolicyVerdict, principal: Principal, context: ToolContext,
        countsAsDenial: Bool = true
    ) async -> ToolResult {
        context.annotations[PolicyVerdictKey.self] = verdict
        if countsAsDenial, lockout.recordDenial(principal.key) {
            logger.notice("client locked out after repeated denials: \(principal.clientName, privacy: .private)")
            onLockout?(principal)
            // Its prompts still waiting are withdrawn: the lockout is the answer to them too (MCP-24).
            await broker.withdrawAll(principalKey: principal.key)
        }
        return ToolResult(failure: ToolFailure(code, message))
    }
}
