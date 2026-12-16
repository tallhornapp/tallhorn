import Foundation
import MCPPolicy
import Observation

/// App-specific wording and test hooks for the approval panel. Everything has a generic default,
/// so a suite app only overrides what its domain calls things.
public struct ApprovalPanelConfiguration: Sendable {
    /// Accessibility identifiers for UI tests. `nil` leaves a control without one.
    public struct Identifiers: Sendable, Hashable {
        public var panel: String?
        public var deny: String?
        public var allowOnce: String?
        public var allowTemporarily: String?
        public var allowForSession: String?
        public var operation: String?
        public var countdown: String?

        public init(
            panel: String? = nil, deny: String? = nil, allowOnce: String? = nil, allowTemporarily: String? = nil,
            allowForSession: String? = nil, operation: String? = nil, countdown: String? = nil
        ) {
            self.panel = panel
            self.deny = deny
            self.allowOnce = allowOnce
            self.allowTemporarily = allowTemporarily
            self.allowForSession = allowForSession
            self.operation = operation
            self.countdown = countdown
        }
    }

    /// The panel's window title, for example "Agent Request".
    public var windowTitle: String
    /// Row label for `ConfirmationRequest.subject`, for example "Connection".
    public var subjectLabel: String
    /// Row label for `ConfirmationRequest.location`, for example "Namespace".
    public var locationLabel: String
    /// Row label for `ConfirmationRequest.impact`, for example "Affected".
    public var impactLabel: String
    /// How long the broker waits before denying; the panel only displays it as a countdown.
    public var timeout: Duration
    /// How long a newly shown panel ignores everything but Deny, so a double-click meant for the previous prompt
    /// can't approve the next one.
    public var armingDelay: Duration
    /// How long a prompt waits before the notification channel reminds the user of it. The panel sits where macOS
    /// shows banners, so posting at once would cover it.
    public var reminderDelay: Duration
    public var identifiers: Identifiers

    public init(
        windowTitle: String? = nil, subjectLabel: String? = nil, locationLabel: String? = nil,
        impactLabel: String? = nil, timeout: Duration = .seconds(120), armingDelay: Duration = .milliseconds(600),
        reminderDelay: Duration = .seconds(20), identifiers: Identifiers = Identifiers()
    ) {
        self.armingDelay = armingDelay
        self.reminderDelay = reminderDelay
        self.windowTitle =
            windowTitle ?? String(localized: "suite.approvalPanel.approvalRequest", defaultValue: "Approval Request")
        self.subjectLabel = subjectLabel ?? String(localized: "suite.approvalPanel.target", defaultValue: "Target")
        self.locationLabel =
            locationLabel ?? String(localized: "suite.approvalPanel.location", defaultValue: "Location")
        self.impactLabel =
            impactLabel ?? String(localized: "suite.approvalPanel.estimatedEffect", defaultValue: "Estimated Effect")
        self.timeout = timeout
        self.identifiers = identifiers
    }
}

/// One way to answer the panel. Maps onto `ConfirmationAnswer`.
public enum ApprovalChoice: Sendable, Hashable {
    case deny
    case allowOnce
    case allowTemporarily(Duration)
    case allowForSession

    public var answer: ConfirmationAnswer {
        switch self {
        case .deny: .deny
        case .allowOnce: .allowOnce
        case .allowTemporarily(let duration): .allowFor(duration)
        case .allowForSession: .allowForSession
        }
    }

    /// Button title as it appears in the panel.
    public var title: String {
        switch self {
        case .deny: String(localized: "suite.approvalPanel.deny", defaultValue: "Deny")
        case .allowOnce: String(localized: "suite.approvalPanel.allowOnce", defaultValue: "Allow Once")
        case .allowForSession:
            String(localized: "suite.approvalPanel.allowForThisSession", defaultValue: "Allow for This Session")
        case .allowTemporarily(let duration):
            Self.temporaryTitle(minutes: max(1, Int(duration.components.seconds / 60)))
        }
    }

    private static func temporaryTitle(minutes: Int) -> String {
        minutes == 1
            ? String(
                localized: "suite.approvalPanel.allowThisClientFor", defaultValue: "Allow This Client for 1 Minute")
            : String(
                localized: "suite.approvalPanel.allowThisClientForMinutes",
                defaultValue: "Allow This Client for \(minutes) Minutes")
    }
}

/// State behind one approval panel: what to show, the countdown, and the single answer.
@Observable
public final class ApprovalPanelModel {
    /// What the panel draws: the request's display copy (`ConfirmationRequest.forDisplay`), never raw client text.
    public let request: ConfirmationRequest
    public let principal: Principal
    public let configuration: ApprovalPanelConfiguration
    /// Time left before the broker denies. Display only.
    public private(set) var remaining: Duration
    /// The answer, once given. Further choices are ignored.
    public private(set) var answer: ConfirmationAnswer?
    /// Prompts queued behind this one, which show once it's answered.
    public internal(set) var waitingBehind = 0

    @ObservationIgnored private let onAnswer: (ConfirmationAnswer) -> Void
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private var arming: Task<Void, Never>?
    /// Whether approving choices are accepted yet (see `ApprovalPanelConfiguration.armingDelay`). Deny always is.
    public private(set) var isArmed = true

    public init(
        request: ConfirmationRequest, principal: Principal, configuration: ApprovalPanelConfiguration = .init(),
        onAnswer: @escaping (ConfirmationAnswer) -> Void
    ) {
        // Agents shape the title, rows and operation (names, namespaces, values): stacked combining marks there would
        // paint over the rest of the panel, and invisible characters could reorder or hide what's being approved.
        self.request = request.forDisplay
        self.principal = principal
        self.configuration = configuration
        self.remaining = configuration.timeout
        self.onAnswer = onAnswer
    }

    /// Extra grant buttons the request offers, in display order.
    public var grantChoices: [ApprovalChoice] {
        var choices: [ApprovalChoice] = []
        if let duration = request.timedGrant { choices.append(.allowTemporarily(duration)) }
        if request.offersSessionGrant { choices.append(.allowForSession) }
        return choices
    }

    /// The client's self-reported name and version, as it may be drawn.
    public var clientName: String { principal.displayClient }

    /// "1:54", for the countdown label.
    public var remainingText: String {
        remaining.formatted(.time(pattern: .minuteSecond))
    }

    /// "Denies automatically in 1 minute, 54 seconds", for VoiceOver.
    public var remainingAccessibilityText: String {
        let spoken = remaining.formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        return String(
            localized: "suite.approvalPanel.deniesAutomaticallyIn", defaultValue: "Denies automatically in \(spoken)")
    }

    /// Records the user's choice. Only the first one counts.
    public func choose(_ choice: ApprovalChoice) {
        guard answer == nil, isArmed || choice == .deny else { return }
        answer = choice.answer
        stopCountdown()
        onAnswer(choice.answer)
    }

    /// Ticks `remaining` down once a second on `clock` until it reaches zero or is stopped.
    public func startCountdown(clock: any Clock<Duration>) {
        stopCountdown()
        let delay = configuration.armingDelay
        if delay > .zero {
            isArmed = false
            arming = Task { [weak self] in
                do { try await clock.sleep(for: delay) } catch { return }
                self?.isArmed = true
            }
        }
        countdown = Task { [weak self] in
            while let self, self.remaining > .zero {
                do { try await clock.sleep(for: .seconds(1)) } catch { return }
                self.remaining = max(.zero, self.remaining - .seconds(1))
            }
        }
    }

    public func stopCountdown() {
        countdown?.cancel()
        countdown = nil
        arming?.cancel()
        arming = nil
    }
}
