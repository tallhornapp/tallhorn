import Foundation
import MCPAppKitUI
import MCPPolicy
import SuiteTestSupport
import Testing
import UserNotifications

@Test("register installs an approval category with Allow Once and Deny actions", .spec("MCP-23"))
func registersCategories() async {
    let center = FakeCenter()
    let channel = NotificationChannel(center: center) { _ in }
    channel.register()
    #expect(
        center.categories.map(\.id) == [
            NotificationChannel.approvalCategory, NotificationChannel.reviewCategory, NotificationChannel.infoCategory,
        ])
    #expect(center.categories[1].actions.map(\.title) == ["Deny"])
    #expect(center.categories[0].actions.map(\.title) == ["Allow Once", "Deny"])
    #expect(await channel.requestAuthorization())
    center.authorized = false
    #expect(await !channel.requestAuthorization())
}

@Test("the first answer wins; later taps and unknown actions change nothing", .spec("MCP-23"))
func firstAnswerWins() async {
    let center = FakeCenter()
    let channel = NotificationChannel(center: center) { _ in }
    var answers: [ConfirmationAnswer] = []
    await channel.postApproval(id: "a", title: "Allow?", body: "b") { answers.append($0) }
    #expect(channel.pendingApprovalIDs == ["a"])
    #expect(!channel.handleResponse(notificationID: "a", actionIdentifier: "something.else"))
    #expect(!channel.handleResponse(notificationID: "a", actionIdentifier: NotificationChannel.defaultAction))
    #expect(channel.handleResponse(notificationID: "a", actionIdentifier: NotificationChannel.allowAction))
    #expect(!channel.handleResponse(notificationID: "a", actionIdentifier: NotificationChannel.denyAction))
    #expect(answers == [.allowOnce] && center.removed == ["a"])

    await channel.postApproval(id: "b", title: "Allow?", body: "b") { answers.append($0) }
    channel.withdrawApproval(id: "b")
    #expect(!channel.handleResponse(notificationID: "b", actionIdentifier: NotificationChannel.allowAction))
    #expect(answers == [.allowOnce] && channel.pendingApprovalIDs.isEmpty)
}

@Test("a request with an operation to review can only be denied from its notification", .spec("MCP-21", "MCP-23"))
func reviewOnlyNotifications() async {
    let center = FakeCenter()
    let channel = NotificationChannel(center: center) { _ in }
    var answers: [ConfirmationAnswer] = []
    await channel.postApproval(id: "w", title: "Allow?", body: "b", allowsApproval: false) { answers.append($0) }
    #expect(center.added.last?.categoryIdentifier == NotificationChannel.reviewCategory)
    #expect(!channel.handleResponse(notificationID: "w", actionIdentifier: NotificationChannel.allowAction))
    #expect(answers.isEmpty && channel.pendingApprovalIDs == ["w"])
    #expect(channel.handleResponse(notificationID: "w", actionIdentifier: NotificationChannel.denyAction))
    #expect(answers == [.deny])
}

@Test("an approval answered while its notification is being posted is taken down again")
func answeredWhilePosting() async {
    let center = FakeCenter()
    center.holdAdds = true
    let channel = NotificationChannel(center: center) { _ in }
    var answers: [ConfirmationAnswer] = []
    let posting = Task { await channel.postApproval(id: "a", title: "t", body: "b") { answers.append($0) } }
    while center.heldAddCount == 0 { await Task.yield() }
    #expect(channel.handleResponse(notificationID: "a", actionIdentifier: NotificationChannel.denyAction))
    center.finishAdd()
    await posting.value
    #expect(answers == [.deny] && center.removed == ["a", "a"])
}

@Test("a failed post leaves the approval answerable from the panel only")
func failedPost() async {
    let center = FakeCenter()
    center.failAdds = true
    let channel = NotificationChannel(center: center) { _ in }
    await channel.postApproval(id: "a", title: "t", body: "b") { _ in }
    #expect(center.added.isEmpty && channel.pendingApprovalIDs == ["a"])
    await channel.postInfo(title: "Opened", body: "b")
    #expect(center.added.isEmpty)
}

@Test("info notices carry a deep link that a click opens", .spec("MCP-38"))
func infoNoticeDeepLink() async throws {
    let center = FakeCenter()
    var opened: [URL] = []
    let channel = NotificationChannel(center: center) { opened.append($0) }
    let link = try #require(URL(string: "suiteapp://tab/42"))
    await channel.postInfo(title: "Opened a tab", body: "In the background", url: link)
    let notice = try #require(center.added.first)
    #expect(notice.categoryIdentifier == NotificationChannel.infoCategory && notice.url == link)
    #expect(
        channel.handleResponse(
            notificationID: notice.id, actionIdentifier: NotificationChannel.defaultAction, url: link))
    #expect(opened == [link])
}

@Test("notifications and categories map onto UserNotifications objects")
func userNotificationsMapping() throws {
    let link = try #require(URL(string: "suiteapp://tab/1"))
    let request = UserNotification(id: "n1", title: "T", body: "B", categoryIdentifier: "c", url: link).unRequest
    #expect(request.identifier == "n1" && request.trigger == nil)
    #expect(request.content.title == "T" && request.content.body == "B")
    #expect(request.content.categoryIdentifier == "c" && request.content.threadIdentifier == "c")
    #expect(UserNotification.url(from: request.content.userInfo) == link)
    #expect(UserNotification(id: "n2", title: "T", body: "B").unRequest.content.userInfo.isEmpty)
    #expect(UserNotification.url(from: [:]) == nil)

    let category = NotificationCategory(
        id: "c", actions: [.init(id: "ok", title: "OK"), .init(id: "no", title: "No", isDestructive: true)]
    ).unCategory
    #expect(category.identifier == "c" && category.actions.map(\.identifier) == ["ok", "no"])
    #expect(category.actions[0].options.isEmpty && category.actions[1].options.contains(.destructive))
}

/// Stands in for `UNUserNotificationCenter`, which needs an app bundle.
private final class FakeSystemCenter: SystemNotificationCenterAPI {
    weak var delegate: (any UNUserNotificationCenterDelegate)?
    var grant: Result<Bool, any Error> = .success(true)
    private(set) var categories: Set<UNNotificationCategory> = []
    private(set) var requests: [UNNotificationRequest] = []
    private(set) var removedDelivered: [String] = []
    private(set) var removedPending: [String] = []

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { try grant.get() }
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) { self.categories = categories }
    func add(_ request: UNNotificationRequest) async throws { requests.append(request) }
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { removedDelivered += identifiers }
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) { removedPending += identifiers }
}

@Test("the system adapter maps onto UNUserNotificationCenter and forwards responses", .spec("MCP-23", "MCP-38"))
func systemAdapter() async throws {
    let system = FakeSystemCenter()
    let adapter = SystemNotificationCenter(center: system)
    #expect(system.delegate === adapter)
    #expect(SystemNotificationCenter.foregroundPresentation == [.banner, .list])

    var opened: [URL] = []
    let channel = NotificationChannel(center: adapter) { opened.append($0) }
    adapter.channel = channel
    channel.register()
    #expect(
        Set(system.categories.map(\.identifier)) == [
            NotificationChannel.approvalCategory, NotificationChannel.reviewCategory,
            NotificationChannel.infoCategory,
        ])
    #expect(await channel.requestAuthorization())
    system.grant = .failure(FakeCenter.AddFailed())
    #expect(await !channel.requestAuthorization())

    var answers: [ConfirmationAnswer] = []
    await channel.postApproval(id: "a", title: "Allow?", body: "b") { answers.append($0) }
    #expect(system.requests.map(\.identifier) == ["a"])
    #expect(adapter.receive(notificationID: "a", actionIdentifier: NotificationChannel.allowAction, userInfo: [:]))
    #expect(answers == [.allowOnce])
    #expect(system.removedDelivered == ["a"] && system.removedPending == ["a"])

    let link = try #require(URL(string: "suiteapp://tab/7"))
    #expect(
        adapter.receive(
            notificationID: "n", actionIdentifier: NotificationChannel.defaultAction,
            userInfo: [UserNotification.urlKey: link.absoluteString]))
    #expect(opened == [link])

    adapter.channel = nil
    #expect(!adapter.receive(notificationID: "n", actionIdentifier: NotificationChannel.defaultAction, userInfo: [:]))
}
