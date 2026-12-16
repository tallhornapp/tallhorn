import Foundation
import MCPCore

/// A request for the user's approval, shown by a `ConfirmationPresenter`.
public struct ConfirmationRequest: Sendable, Hashable {
    /// Grants the user may give beyond "allow once".
    public enum GrantOption: Sendable, Hashable {
        /// "Allow this client for N minutes".
        case timed(Duration)
        /// "Allow for this session".
        case session
    }

    /// A short label shown next to the subject, for example a deployment environment.
    public struct Tag: Sendable, Hashable {
        /// Semantic color of the tag. Presenters map it to system colors; `custom` carries a
        /// user-chosen sRGB color (components in 0...1).
        public enum Tone: Sendable, Hashable {
            case neutral, positive, caution, critical
            case custom(red: Double, green: Double, blue: Double)
        }

        public var text: String
        public var tone: Tone

        public init(_ text: String, tone: Tone = .neutral) {
            self.text = text
            self.tone = tone
        }
    }

    /// Specific question, for example "Allow Claude Code to delete 12 documents?".
    public var title: String
    /// One or two sentences of context (connection, namespace, estimated effect).
    public var summary: String
    /// The full operation, shown monospaced.
    public var detail: String?
    /// Grants for this scope skip future prompts. `nil` disables grants for this request.
    public var grantScope: String?
    public var grantOptions: [GrantOption]
    /// Progress message sent to the client while it waits.
    public var waitingMessage: String
    /// What the operation acts on, for example a connection name. Optional structured context
    /// that presenters show as labelled rows; `summary` stays the plain-text fallback.
    public var subject: String?
    /// A tag shown next to `subject`, for example "Production".
    public var subjectTag: Tag?
    /// What `subject` is ("Dashboard"), when not the presenter's default label.
    public var subjectLabel: String?
    /// Where inside the subject, for example a namespace or path.
    public var location: String?
    /// What `location` is ("File"), when not the presenter's default label.
    public var locationLabel: String?
    /// The estimated effect, for example "About 12 documents".
    public var impact: String?
    /// Allowing it discards something (unsaved work, a file). Such a request is approved only in the panel, whose
    /// Allow button arms after a moment, never from a notification's banner.
    public var isDestructive: Bool

    public init(
        title: String, summary: String, detail: String? = nil, grantScope: String? = nil,
        grantOptions: [GrantOption] = [], waitingMessage: String = "Waiting for approval…",
        subject: String? = nil, subjectTag: Tag? = nil, subjectLabel: String? = nil, location: String? = nil,
        locationLabel: String? = nil, impact: String? = nil, coalesces: Bool = true, isDestructive: Bool = false
    ) {
        self.subjectLabel = subjectLabel
        self.locationLabel = locationLabel
        self.coalesces = coalesces
        self.isDestructive = isDestructive
        self.title = title
        self.summary = summary
        self.detail = detail
        self.grantScope = grantScope
        self.grantOptions = grantScope == nil ? [] : grantOptions
        self.waitingMessage = waitingMessage
        self.subject = subject
        self.subjectTag = subjectTag
        self.location = location
        self.impact = impact
    }

    /// Whether identical concurrent requests may share one answer. Writes must not: one approval would run
    /// the operation twice.
    public var coalesces: Bool

    /// Identical requests from the same principal share one prompt; nil when this one never shares. A destructive
    /// request never does: one Allow must not discard two things that read alike.
    public var coalescingKey: String? {
        guard coalesces, !isDestructive else { return nil }
        return [
            title, summary, detail ?? "", grantScope ?? "", subject ?? "", subjectTag?.text ?? "", location ?? "",
            impact ?? "",
        ]
        .joined(separator: "\u{1F}")
    }

    /// The timed grant offered, if any ("Allow this client for N minutes").
    public var timedGrant: Duration? {
        for case .timed(let duration) in grantOptions { return duration }
        return nil
    }

    /// Whether "Allow for this session" is offered.
    public var offersSessionGrant: Bool { grantOptions.contains(.session) }

    /// Whether a notification may offer Allow: only for a prompt with nothing to review and nothing to lose. An
    /// operation is approved where it's shown in full, and a destructive request where Allow arms after a moment.
    public var allowsNotificationApproval: Bool { detail == nil && !isDestructive }

    /// The title as it may be drawn (as in `forDisplay`), without preparing the rest: lists of waiting prompts show
    /// only this, and an operation can run to megabytes.
    public var displayTitle: String { DisplayText.line(title, limit: Self.displayTitleLimit) }

    /// The request as it may be drawn: every text a client or agent could have shaped is passed through
    /// `DisplayText`, so stacked combining marks can't paint over the rest of the prompt and invisible characters
    /// can't hide or reorder it. Rows are one line each; the operation is kept whole (approvals show all they
    /// approve) with its invisible characters made visible.
    public var forDisplay: ConfirmationRequest {
        var copy = self
        copy.title = displayTitle
        copy.summary = DisplayText.line(summary, limit: Self.displaySummaryLimit)
        copy.detail = detail.map { DisplayText.block($0) }
        copy.subject = subject.map { DisplayText.line($0, limit: Self.displayRowLimit) }
        copy.subjectLabel = subjectLabel.map { DisplayText.line($0, limit: Self.displayRowLimit) }
        copy.location = location.map { DisplayText.line($0, limit: Self.displayRowLimit) }
        copy.locationLabel = locationLabel.map { DisplayText.line($0, limit: Self.displayRowLimit) }
        copy.impact = impact.map { DisplayText.line($0, limit: Self.displayRowLimit) }
        copy.subjectTag = subjectTag.map { Tag(DisplayText.line($0.text, limit: Self.displayRowLimit), tone: $0.tone) }
        copy.waitingMessage = DisplayText.line(waitingMessage, limit: Self.displayRowLimit)
        return copy
    }

    /// Unicode scalars shown per field. Rows are one truncated line anyway; the cap bounds layout work.
    static let displayTitleLimit = 300
    static let displaySummaryLimit = 600
    static let displayRowLimit = 400
}

/// What the policy says about one call.
public enum PolicyDecision: Sendable, Hashable {
    /// Run it; redact the result with `redactor`.
    case allow(redactor: Redactor = .none)
    /// Ask the user first.
    case confirm(ConfirmationRequest, redactor: Redactor = .none)
    /// Refuse, with an actionable message.
    case deny(code: ToolErrorCode, message: String)
}

/// Decides every tool call before any I/O happens. Apps implement it with their permission model.
public protocol PolicyEngine: Sendable {
    func decide(_ call: ToolCall, principal: Principal) async -> PolicyDecision
}

/// How the policy layer settled a call, for the audit log.
public enum PolicyVerdict: String, Sendable, Hashable, CaseIterable {
    case allowed
    case confirmed
    case deniedByPolicy
    case rejectedByUser
    case timeout
    /// The caller went away (cancelled, disconnected) while the user was being asked: nobody answered.
    case cancelled
}

/// `PolicyVerdict` annotation.
public enum PolicyVerdictKey: RequestAnnotationKey {
    public typealias Value = PolicyVerdict
}

/// The redactor the policy chose for a call, so the audit log redacts arguments the same way.
public enum RedactorKey: RequestAnnotationKey {
    public typealias Value = Redactor
}
