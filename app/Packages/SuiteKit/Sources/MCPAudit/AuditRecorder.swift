import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import Synchronization
import os

/// How many audit records couldn't be stored. A storage error mustn't lose requests silently: the app shows the
/// count, so the user knows the log is incomplete.
public final class AuditHealth: Sendable {
    private let dropped = Mutex(0)

    public init() {}

    /// Records that failed to append since the recorder was made.
    public var droppedRecords: Int { dropped.withLock { $0 } }

    func recordDrop() -> Int {
        dropped.withLock { count in
            count += 1
            return count
        }
    }
}

/// Turns every request the engine handles into exactly one audit record.
public struct AuditRecorder: RequestObserver {
    public let store: AuditStore
    /// Applied to arguments in addition to the redactor the policy chose for the call.
    public let redactor: Redactor
    /// The app's redaction rules as they are now, applied to every request's arguments. The policy chooses a redactor
    /// only for calls it lets run, so without this a refused call's arguments would get the built-in patterns alone.
    public let currentRedactor: (@Sendable () async -> Redactor)?
    /// Top-level argument keys whose values are never stored (for example document bodies);
    /// they are replaced by a short summary.
    public let omittedArgumentKeys: Set<String>
    /// The app's own redaction of a call's arguments, for values no key names (the values a filter compares a field
    /// with, say). Runs with each redactor, after it.
    public let redactArguments: (@Sendable (_ arguments: JSONValue, _ redactor: Redactor) -> JSONValue)?
    /// Called after each append (for a live feed in the UI).
    public let onAppend: (@Sendable (AuditRecord) -> Void)?
    /// Counts records the store refused.
    public let health: AuditHealth
    /// Called after a record couldn't be stored, with how many have been lost so far.
    public let onFailure: (@Sendable (_ droppedRecords: Int) -> Void)?
    private let logger = Logger(subsystem: "com.suite.mcp", category: "audit")

    public init(
        store: AuditStore, redactor: Redactor = Redactor(patterns: Redactor.commonSecretPatterns),
        omittedArgumentKeys: Set<String> = [], health: AuditHealth = AuditHealth(),
        onAppend: (@Sendable (AuditRecord) -> Void)? = nil,
        onFailure: (@Sendable (_ droppedRecords: Int) -> Void)? = nil,
        currentRedactor: (@Sendable () async -> Redactor)? = nil,
        redactArguments: (@Sendable (_ arguments: JSONValue, _ redactor: Redactor) -> JSONValue)? = nil
    ) {
        self.store = store
        self.redactor = redactor
        self.currentRedactor = currentRedactor
        self.omittedArgumentKeys = omittedArgumentKeys
        self.redactArguments = redactArguments
        self.health = health
        self.onAppend = onAppend
        self.onFailure = onFailure
    }

    public func requestCompleted(_ request: RequestRecord) async {
        // Only arguments are redacted: a request without any needn't wait for the rules.
        let rules = request.arguments == nil ? nil : await currentRedactor?()
        let record = makeRecord(request, rules: rules)
        // A request the client abandoned (it disconnected while waiting for approval) arrives in a cancelled task,
        // and GRDB refuses to start a write in one. The record must still be written: run it in a task of its own.
        let store = store
        let result = await Task { try await store.append(record) }.result
        switch result {
        case .success(let stored):
            onAppend?(stored)
        case .failure(let error):
            let dropped = health.recordDrop()
            logger.error("audit append failed (\(dropped) lost): \(String(describing: error), privacy: .private)")
            onFailure?(dropped)
        }
    }

    /// The audit record for a request (not yet stored).
    /// - Parameter rules: the app's current redaction rules (`currentRedactor`), applied to the arguments too.
    public func makeRecord(_ request: RequestRecord, rules: Redactor? = nil) -> AuditRecord {
        let verdict = request.annotations[PolicyVerdictKey.self]
        let resource = request.annotations[ResourceAnnotationKey.self]
        let (decision, errorCode) = Self.decision(
            outcome: request.outcome, verdict: verdict,
            changeStarted: request.annotations[ChangeStartedKey.self] == true)
        let redactors = [redactor, rules, request.annotations[RedactorKey.self]].compactMap(\.self)
        return AuditRecord(
            timestamp: request.startedAt, clientName: request.client?.name ?? Principal.unknownClientName,
            clientVersion: request.client?.version, verifiedIdentity: request.connection.verifiedIdentity,
            transport: request.connection.transport, connectionID: resource?.connectionID,
            namespace: resource?.namespace, method: request.method, tool: request.toolName,
            arguments: request.arguments.map { sanitize($0, redactors: redactors) },
            decision: decision, itemCount: request.annotations[ItemCountAnnotationKey.self],
            durationMilliseconds: Self.milliseconds(request.duration), errorCode: errorCode)
    }

    /// - Parameter changeStarted: a tool that can change something had started running (`ChangeStartedKey`).
    static func decision(outcome: RequestOutcome, verdict: PolicyVerdict?, changeStarted: Bool = false)
        -> (AuditDecision, String?)
    {
        let policyDecision: AuditDecision? = verdict.map {
            switch $0 {
            case .allowed: .allowed
            case .confirmed: .confirmed
            case .deniedByPolicy: .deniedByPolicy
            case .rejectedByUser: .rejectedByUser
            case .timeout: .timeout
            case .cancelled: .cancelled
            }
        }
        // What the policy refused stays refused; a request that ended because its client went away is cancelled,
        // never put down to the user. Cancelled after a change started, it may have partly happened: never shown
        // like a request that was stopped before it ran.
        let refused: Set<AuditDecision> = [.deniedByPolicy, .rejectedByUser, .timeout]
        let cancelled: AuditDecision = changeStarted ? .interrupted : .cancelled
        switch outcome {
        case .succeeded:
            return (policyDecision ?? .allowed, nil)
        case .toolError(let code):
            if let policyDecision, refused.contains(policyDecision) { return (policyDecision, code.rawValue) }
            if code == .cancelled || policyDecision == .cancelled { return (cancelled, code.rawValue) }
            return (.error, code.rawValue)
        case .protocolError(let code):
            return (.error, "jsonrpc\(code)")
        case .transportRefused(let status):
            return (.error, "http\(status)")
        case .cancelled:
            if let policyDecision, refused.contains(policyDecision) { return (policyDecision, "cancelled") }
            return (cancelled, "cancelled")
        }
    }

    private func sanitize(_ arguments: JSONValue, redactors: [Redactor]) -> String {
        var value = arguments
        if case .object(var object) = value {
            for key in omittedArgumentKeys where object[key] != nil {
                object[key] = .string(Self.omissionSummary(object[key] ?? .null))
            }
            value = .object(object)
        }
        for redactor in redactors {
            value = Self.scrubbingText(redactor.redact(value), with: redactor)
            if let redactArguments { value = redactArguments(value, redactor) }
        }
        return AuditStore.truncate(value.jsonText, limit: AuditStore.argumentLimit)
    }

    /// Text inside the arguments (a query's source, say) with the `key: value` pairs the redactor hides in data. Each
    /// text is first cut to what the log could keep of it, so a peer's megabytes cost no more than that.
    static func scrubbingText(_ value: JSONValue, with redactor: Redactor) -> JSONValue {
        switch value {
        case .string(let text): .string(redactor.scrub(AuditStore.truncate(text, limit: AuditStore.argumentLimit)))
        case .array(let array): .array(array.map { scrubbingText($0, with: redactor) })
        case .object(let object): .object(object.mapValues { scrubbingText($0, with: redactor) })
        default: value
        }
    }

    static func omissionSummary(_ value: JSONValue) -> String {
        switch value {
        case .array(let array): "[omitted: \(array.count) items]"
        case .object(let object): "[omitted: \(object.count) fields]"
        default: "[omitted]"
        }
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }
}
