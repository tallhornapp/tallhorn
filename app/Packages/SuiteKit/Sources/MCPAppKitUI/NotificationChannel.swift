import AppKit
import MCPPolicy
import UserNotifications
import os

/// A user notification, independent of `UserNotifications` so it can be recorded in tests.
nonisolated public struct UserNotification: Sendable, Hashable {
    public var id: String
    public var title: String
    public var body: String
    public var categoryIdentifier: String
    /// Opened when the user clicks the notification.
    public var url: URL?

    public init(id: String, title: String, body: String, categoryIdentifier: String = "", url: URL? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.categoryIdentifier = categoryIdentifier
        self.url = url
    }

    /// Key under which `url` travels in `UNNotificationContent.userInfo`.
    public static let urlKey = "suite.url"

    /// The `UserNotifications` request for this notification.
    public var unRequest: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = categoryIdentifier
        content.threadIdentifier = categoryIdentifier
        if let url { content.userInfo = [Self.urlKey: url.absoluteString] }
        return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }
}

/// A notification category with its action buttons.
nonisolated public struct NotificationCategory: Sendable, Hashable {
    public struct Action: Sendable, Hashable {
        public var id: String
        public var title: String
        public var isDestructive: Bool

        public init(id: String, title: String, isDestructive: Bool = false) {
            self.id = id
            self.title = title
            self.isDestructive = isDestructive
        }
    }

    public var id: String
    public var actions: [Action]

    public init(id: String, actions: [Action]) {
        self.id = id
        self.actions = actions
    }

    /// The `UserNotifications` category.
    public var unCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: id,
            actions: actions.map {
                UNNotificationAction(
                    identifier: $0.id, title: $0.title, options: $0.isDestructive ? [.destructive] : [])
            },
            intentIdentifiers: [])
    }
}

/// The part of `UNUserNotificationCenter` the channel uses. Tests pass a fake; the system center
/// needs an app bundle and the user's authorization.
public protocol UserNotificationCenter: AnyObject {
    func requestAuthorization() async -> Bool
    func setCategories(_ categories: [NotificationCategory])
    func add(_ notification: UserNotification) async throws
    func remove(identifiers: [String])
}

/// Notifications for agent activity: approval requests with Allow/Deny actions (a second channel
/// next to the panel) and informational notices with a deep link.
///
/// Wire the system center's delegate to `handleResponse` (``SystemNotificationCenter`` does this).
public final class NotificationChannel {
    public static let approvalCategory = "suite.mcp.approval"
    public static let reviewCategory = "suite.mcp.review"
    public static let infoCategory = "suite.mcp.info"
    public static let allowAction = "suite.mcp.approval.allow"
    public static let denyAction = "suite.mcp.approval.deny"
    /// The action identifier for a click on the notification itself.
    public static let defaultAction = UNNotificationDefaultActionIdentifier

    private let center: any UserNotificationCenter
    private let openURL: (URL) -> Void
    private let logger = Logger(subsystem: "com.suite.mcp", category: "notifications")
    private var pendingApprovals: [String: (ConfirmationAnswer) -> Void] = [:]

    /// - Parameter openURL: opens a notice's deep link when the user clicks it, usually by routing
    ///   it through the app's URL handler (`NSWorkspace.shared.open`).
    public init(center: any UserNotificationCenter, openURL: @escaping (URL) -> Void) {
        self.center = center
        self.openURL = openURL
    }

    /// Approval requests waiting for an answer through a notification.
    /// Pending approvals whose notification can only deny.
    private var reviewOnly: Set<String> = []

    public var pendingApprovalIDs: Set<String> { Set(pendingApprovals.keys) }

    /// The categories and actions this channel posts with.
    public static var categories: [NotificationCategory] {
        [
            NotificationCategory(
                id: approvalCategory,
                actions: [
                    .init(
                        id: allowAction,
                        title: String(localized: "suite.notificationChannel.allowOnce", defaultValue: "Allow Once")),
                    .init(
                        id: denyAction, title: String(localized: "suite.notificationChannel.deny", defaultValue: "Deny")
                    ),
                ]),
            // Requests with an operation to review: approving needs the panel, which shows it in full.
            NotificationCategory(
                id: reviewCategory,
                actions: [
                    .init(
                        id: denyAction, title: String(localized: "suite.notificationChannel.deny", defaultValue: "Deny")
                    )
                ]),
            NotificationCategory(id: infoCategory, actions: []),
        ]
    }

    /// Registers the categories. Call once at launch.
    public func register() {
        center.setCategories(Self.categories)
    }

    /// Asks for permission to post; the panel works without it.
    public func requestAuthorization() async -> Bool {
        await center.requestAuthorization()
    }

    /// Posts an approval notification. `onAnswer` runs at most once, for the first Allow or Deny;
    /// nothing runs after `withdrawApproval(id:)`.
    /// - Parameter allowsApproval: false when the user must see the operation first: the notification can only deny.
    public func postApproval(
        id: String, title: String, body: String, allowsApproval: Bool = true,
        onAnswer: @escaping (ConfirmationAnswer) -> Void
    ) async {
        pendingApprovals[id] = onAnswer
        if allowsApproval { reviewOnly.remove(id) } else { reviewOnly.insert(id) }
        let notification = UserNotification(
            id: id, title: title, body: body,
            categoryIdentifier: allowsApproval ? Self.approvalCategory : Self.reviewCategory)
        do {
            try await center.add(notification)
        } catch {
            logger.error("approval notification failed: \(error.localizedDescription, privacy: .public)")
        }
        // Answered while posting: take the notification back down.
        if pendingApprovals[id] == nil { center.remove(identifiers: [id]) }
    }

    /// Removes a pending approval notification after the prompt was settled elsewhere.
    public func withdrawApproval(id: String) {
        pendingApprovals[id] = nil
        reviewOnly.remove(id)
        center.remove(identifiers: [id])
    }

    /// Posts a notice, for example "Opened a tab in the background", with an optional deep link.
    public func postInfo(title: String, body: String, url: URL? = nil) async {
        let notification = UserNotification(
            id: UUID().uuidString, title: title, body: body, categoryIdentifier: Self.infoCategory, url: url)
        do {
            try await center.add(notification)
        } catch {
            logger.error("notice failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Handles the user's response to a notification. Returns whether it changed anything.
    ///
    /// Allow means allow once; a click on the notification body answers nothing (the panel is
    /// still up) but opens the notification's link, if any.
    @discardableResult
    public func handleResponse(notificationID: String, actionIdentifier: String, url: URL? = nil) -> Bool {
        switch actionIdentifier {
        case Self.allowAction, Self.denyAction:
            // Allow is only offered in the approval category; an Allow for a review-only request is ignored.
            if actionIdentifier == Self.allowAction, reviewOnly.contains(notificationID) { return false }
            reviewOnly.remove(notificationID)
            guard let onAnswer = pendingApprovals.removeValue(forKey: notificationID) else { return false }
            center.remove(identifiers: [notificationID])
            onAnswer(actionIdentifier == Self.allowAction ? .allowOnce : .deny)
            return true
        case Self.defaultAction:
            guard let url else { return false }
            openURL(url)
            return true
        default:
            return false
        }
    }
}

/// The `UNUserNotificationCenter` calls ``SystemNotificationCenter`` makes. The system center conforms
/// as is; tests pass a fake because the real one needs an app bundle.
public protocol SystemNotificationCenterAPI: AnyObject {
    var delegate: (any UNUserNotificationCenterDelegate)? { get set }
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func add(_ request: UNNotificationRequest) async throws
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: SystemNotificationCenterAPI {}

/// `UNUserNotificationCenter` behind `UserNotificationCenter`, forwarding responses to a channel.
///
/// The app creates it with `UNUserNotificationCenter.current()`, which needs an app bundle.
public final class SystemNotificationCenter: NSObject, UserNotificationCenter, UNUserNotificationCenterDelegate {
    /// How notifications show while the app is frontmost: approvals matter even then.
    public nonisolated static let foregroundPresentation: UNNotificationPresentationOptions = [.banner, .list]

    private let center: any SystemNotificationCenterAPI
    /// Receives the user's responses; set it to the channel built on this center.
    public weak var channel: NotificationChannel?

    public init(center: any SystemNotificationCenterAPI) {
        self.center = center
        super.init()
        center.delegate = self
    }

    public func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    public func setCategories(_ categories: [NotificationCategory]) {
        center.setNotificationCategories(Set(categories.map(\.unCategory)))
    }

    public func add(_ notification: UserNotification) async throws {
        try await center.add(notification.unRequest)
    }

    public func remove(identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    /// Forwards a response to the channel; the delegate callback unpacks the system objects into this.
    @discardableResult
    public func receive(notificationID: String, actionIdentifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        let url = UserNotification.url(from: userInfo)
        return channel?.handleResponse(notificationID: notificationID, actionIdentifier: actionIdentifier, url: url)
            ?? false
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        let (id, action, link) = (request.identifier, response.actionIdentifier, request.content.userInfo)
        let info = UserNotification.url(from: link).map { [UserNotification.urlKey: $0.absoluteString] } ?? [:]
        await MainActor.run { _ = receive(notificationID: id, actionIdentifier: action, userInfo: info) }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.foregroundPresentation
    }
}

nonisolated extension UserNotification {
    /// The deep link stored in a notification's `userInfo`.
    public static func url(from userInfo: [AnyHashable: Any]) -> URL? {
        (userInfo[urlKey] as? String).flatMap(URL.init(string:))
    }
}
