import AppKit
import BisonAXID
import BisonFeatures
import MCPAppKitUI
import UserNotifications

extension AppEnvironment {
    /// The running app's environment: `live` plus the real approval panel (MCP-21), notifications when Bison isn't
    /// in front (MCP-22) and best-effort activation (MCP-38). Tests use `live` with fakes instead.
    public static func withAgentUI(
        configuration: LaunchConfiguration = .resolve(),
        notificationCenter: @autoclosure () -> any SystemNotificationCenterAPI = UNUserNotificationCenter.current()
    ) -> AppEnvironment {
        // UI tests must not trigger the notification permission prompt.
        let notifications: NotificationChannel? =
            configuration.isTesting ? nil : Self.makeNotificationChannel(notificationCenter())
        let presenter = ApprovalPanelPresenter(
            configuration: ApprovalPanelConfiguration(
                windowTitle: String(localized: "agentsComposition.agentRequest", defaultValue: "Agent Request"),
                subjectLabel: String(localized: "common.connection", defaultValue: "Connection"),
                locationLabel: String(localized: "agentsComposition.namespace", defaultValue: "Namespace"),
                impactLabel: String(localized: "agentsComposition.affected", defaultValue: "Affected"),
                identifiers: .init(
                    panel: AXID.Approval.panel, deny: AXID.Approval.deny, allowOnce: AXID.Approval.allowOnce,
                    allowTemporarily: AXID.Approval.allowTemporarily, allowForSession: AXID.Approval.allowForSession,
                    operation: AXID.Approval.operation, countdown: AXID.Approval.countdown)),
            notifications: notifications)
        let activation = ActivationController(
            clock: ContinuousClock(),
            isUserTyping: { NSApp.keyWindow?.firstResponder is NSText },
            isApprovalPanelOpen: { presenter.isShowingPanel })
        let environment = live(
            configuration: configuration, presenter: presenter, open: { NSWorkspace.shared.open($0) },
            activate: { await activation.activate().isActive })
        // The list holds the prompt on screen too: the rest are waiting behind it.
        environment.agents.onPendingApprovalsChange = { presenter.setWaitingBehind($0.count - 1) }
        askForNotifications(through: notifications, when: environment.agents)
        // Agents reach Bison from launch, not from when a main window first appears: a relaunch that restores only
        // Settings, or none, must not leave configured clients unable to connect (MCP-01).
        environment.agents.launch()
        return environment
    }

    /// Notification permission is asked for when the user allows agents (MCP-23's reminders), never at launch.
    static func askForNotifications(through channel: NotificationChannel?, when agents: AgentsHost) {
        guard let channel else { return }
        agents.requestNotificationPermission = { _ = await channel.requestAuthorization() }
    }

    static func makeNotificationChannel(_ center: any SystemNotificationCenterAPI) -> NotificationChannel {
        let system = SystemNotificationCenter(center: center)
        let channel = NotificationChannel(center: system) { url in NSWorkspace.shared.open(url) }
        system.channel = channel
        channel.register()
        return channel
    }
}
