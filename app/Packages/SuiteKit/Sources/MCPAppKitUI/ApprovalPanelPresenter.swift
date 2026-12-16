import AppKit
import MCPPolicy
import os

/// Asks the user with a native, non-activating approval panel, plus an optional notification with
/// a Deny action as a second channel: a reminder posted once a prompt has waited `reminderDelay`. The first answer
/// from either channel wins.
///
/// Pass it to the `ConfirmationBroker` (which owns the fail-closed timeout and coalescing). When the
/// broker stops waiting it cancels the presenting Task; the panel then closes and the answer is
/// `.deny`. Concurrent calls queue here too, so only one panel is ever on screen.
public nonisolated final class ApprovalPanelPresenter: ConfirmationPresenter, Sendable {
    private let coordinator: ApprovalCoordinator

    /// - Parameters:
    ///   - configuration: the app's wording, countdown length and UI-test identifiers.
    ///   - host: shows the panel; defaults to the real floating `NSPanel`.
    ///   - notifications: the second channel, or `nil` for the panel alone.
    ///   - clock: drives the on-screen countdown.
    @MainActor
    public init(
        configuration: ApprovalPanelConfiguration = .init(), host: (any ApprovalPanelHost)? = nil,
        notifications: NotificationChannel? = nil, clock: any Clock<Duration> = ContinuousClock()
    ) {
        coordinator = ApprovalCoordinator(
            configuration: configuration, host: host ?? ApprovalPanelController(), notifications: notifications,
            clock: clock)
    }

    public func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        await coordinator.present(request, principal: principal)
    }

    /// Whether a panel is on screen; the app feeds this to `ActivationController`.
    @MainActor public var isShowingPanel: Bool { coordinator.isShowingPanel }

    /// Prompts waiting behind the one on screen.
    @MainActor public var queuedCount: Int { coordinator.queuedCount }

    /// The model on screen, for the app's tests and menu commands.
    @MainActor public var currentModel: ApprovalPanelModel? { coordinator.currentModel }

    /// Prompts the app's confirmation broker holds back while this one shows (it presents one at a time), so the card
    /// can say how many more are waiting.
    @MainActor public func setWaitingBehind(_ count: Int) {
        coordinator.externalWaiting = max(0, count)
    }
}

/// Queues prompts, shows one at a time and resumes each caller exactly once.
final class ApprovalCoordinator {
    private struct Entry {
        let id: UUID
        let request: ConfirmationRequest
        let principal: Principal
        let continuation: CheckedContinuation<ConfirmationAnswer, Never>
    }

    private let configuration: ApprovalPanelConfiguration
    private let host: any ApprovalPanelHost
    private let notifications: NotificationChannel?
    private let clock: any Clock<Duration>
    private let logger = Logger(subsystem: "com.suite.mcp", category: "approval-panel")

    private var queue: [Entry] = [] {
        didSet { current?.model.waitingBehind = waitingBehind }
    }
    /// Prompts waiting outside this coordinator (the broker's queue).
    var externalWaiting = 0 {
        didSet { current?.model.waitingBehind = waitingBehind }
    }
    private var waitingBehind: Int { queue.count + externalWaiting }
    private var current: (entry: Entry, model: ApprovalPanelModel)?
    /// Posts the current prompt's notification after `reminderDelay`; cancelled when the prompt is answered.
    private var reminder: Task<Void, Never>?

    init(
        configuration: ApprovalPanelConfiguration, host: any ApprovalPanelHost, notifications: NotificationChannel?,
        clock: any Clock<Duration>
    ) {
        self.configuration = configuration
        self.host = host
        self.notifications = notifications
        self.clock = clock
    }

    var isShowingPanel: Bool { current != nil }
    var queuedCount: Int { queue.count }
    var currentModel: ApprovalPanelModel? { current?.model }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Already cancelled: fail closed without flashing a panel.
                guard !Task.isCancelled else { return continuation.resume(returning: .deny) }
                queue.append(Entry(id: id, request: request, principal: principal, continuation: continuation))
                showNextIfIdle()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    /// An answer from either channel. Answers for a prompt that is no longer on screen are ignored.
    func resolve(_ id: UUID, _ answer: ConfirmationAnswer) {
        guard current?.entry.id == id else {
            logger.info("ignored a late approval answer")
            return
        }
        finishCurrent(answer)
    }

    private func cancel(_ id: UUID) {
        if current?.entry.id == id { return finishCurrent(.deny) }
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(returning: .deny)
    }

    private func finishCurrent(_ answer: ConfirmationAnswer) {
        guard let (entry, model) = current else { return }
        current = nil
        reminder?.cancel()
        reminder = nil
        model.stopCountdown()
        host.dismiss()
        notifications?.withdrawApproval(id: entry.id.uuidString)
        entry.continuation.resume(returning: answer)
        showNextIfIdle()
    }

    private func showNextIfIdle() {
        guard current == nil, !queue.isEmpty else { return }
        let entry = queue.removeFirst()
        let id = entry.id
        let model = ApprovalPanelModel(
            request: entry.request, principal: entry.principal, configuration: configuration
        ) { [weak self] answer in self?.resolve(id, answer) }
        current = (entry, model)
        model.waitingBehind = waitingBehind
        host.show(model)
        model.startCountdown(clock: clock)
        guard let notifications else { return }
        // The model's request is the display copy: the notification draws the same safe text as the panel.
        let title = model.request.title
        let body = model.request.summary
        // A reminder only denies: approving happens on the card, where the operation shows in full and the buttons arm
        // first (a banner's Allow has no arming delay, and it slides in while the user is reading the card).
        let allowsApproval = false
        let delay = configuration.reminderDelay
        let clock = clock
        reminder = Task { [weak self] in
            // A reminder: the panel sits where macOS shows banners, so a notification posted at once would cover it.
            if delay > .zero {
                do { try await clock.sleep(for: delay) } catch { return }
            }
            // The prompt may have been answered meanwhile; don't post a stale notification.
            guard self?.current?.entry.id == id else { return }
            await notifications.postApproval(
                id: id.uuidString, title: title, body: body, allowsApproval: allowsApproval
            ) { [weak self] answer in
                self?.resolve(id, answer)
            }
        }
    }
}
