import Foundation
import MCPAppKitUI
import MCPPolicy
import SuiteTestSupport
import Testing

private func makePresenter(
    notifications: NotificationChannel? = nil, clock: TestClock = TestClock()
) -> (ApprovalPanelPresenter, FakeHost) {
    let host = FakeHost()
    // Arming and the notification's reminder delay are covered on their own below; the other tests answer at once.
    let presenter = ApprovalPanelPresenter(
        configuration: ApprovalPanelConfiguration(armingDelay: .zero, reminderDelay: .zero), host: host,
        notifications: notifications, clock: clock)
    return (presenter, host)
}

@Test("Allow Once and Deny answer the waiting call and close the panel", .spec("MCP-21"))
func allowOnceAndDeny() async {
    let (presenter, host) = makePresenter()
    async let first = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    #expect(presenter.isShowingPanel && host.isVisible)
    #expect(presenter.currentModel === host.shown[0])
    #expect(host.shown[0].request == deleteRequest && host.shown[0].grantChoices.isEmpty)
    host.shown[0].choose(.allowOnce)
    #expect(await first == .allowOnce)
    #expect(!presenter.isShowingPanel && !host.isVisible)

    async let second = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(2)
    host.shown[1].choose(.deny)
    host.shown[1].choose(.allowOnce)  // a second click is ignored
    #expect(await second == .deny)
    #expect(host.shown[1].answer == .deny && host.dismissCount == 2)
}

@Test("grant buttons appear only when the request offers them and map to grants", .spec("MCP-21"))
func grantChoices() async {
    let (presenter, host) = makePresenter()
    async let timed = presenter.present(insertRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    let model = host.shown[0]
    #expect(model.grantChoices == [.allowTemporarily(.seconds(900)), .allowForSession])
    model.choose(.allowTemporarily(.seconds(900)))
    #expect(await timed == .allowFor(.seconds(900)))

    async let session = presenter.present(insertRequest, principal: unverifiedClient)
    await host.waitForShown(2)
    host.shown[1].choose(.allowForSession)
    #expect(await session == .allowForSession)
}

@Test("concurrent calls queue: one panel at a time, in arrival order", .spec("MCP-23"))
func concurrentCallsQueue() async {
    let (presenter, host) = makePresenter()
    async let a = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    async let b = presenter.present(insertRequest, principal: unverifiedClient)
    while presenter.queuedCount < 1 { await Task.yield() }
    #expect(host.shown.count == 1)
    #expect(host.shown[0].waitingBehind == 1)  // the card says another request is waiting
    host.shown[0].choose(.deny)
    #expect(await a == .deny)
    await host.waitForShown(2)
    #expect(host.shown[1].request == insertRequest && presenter.queuedCount == 0)
    #expect(host.shown[1].waitingBehind == 0)
    // The app's broker holds more behind the card: the card counts those too.
    presenter.setWaitingBehind(2)
    #expect(host.shown[1].waitingBehind == 2)
    presenter.setWaitingBehind(-1)  // the broker's list emptied before the card closed
    #expect(host.shown[1].waitingBehind == 0)
    host.shown[1].choose(.allowOnce)
    #expect(await b == .allowOnce)
}

@Test("cancelling the waiting Task closes the panel and denies; late answers are ignored", .spec("MCP-22"))
func cancellationDenies() async {
    let (presenter, host) = makePresenter()
    let showing = Task { await presenter.present(deleteRequest, principal: unverifiedClient) }
    await host.waitForShown(1)
    let queued = Task { await presenter.present(insertRequest, principal: unverifiedClient) }
    while presenter.queuedCount < 1 { await Task.yield() }

    queued.cancel()
    #expect(await queued.value == .deny)
    #expect(presenter.queuedCount == 0 && host.shown.count == 1)

    showing.cancel()
    #expect(await showing.value == .deny)
    #expect(!presenter.isShowingPanel && host.dismissCount == 1)
    host.shown[0].choose(.allowOnce)  // after the fact: changes nothing
    #expect(host.shown.count == 1 && host.dismissCount == 1)

    let early = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await presenter.present(deleteRequest, principal: unverifiedClient)
    }
    #expect(await early.value == .deny)
    #expect(host.shown.count == 1)
}

@Test("the broker's timeout withdraws the panel and fails closed", .spec("MCP-22"))
func brokerTimeoutClosesPanel() async {
    let clock = TestClock()
    let (presenter, host) = makePresenter(clock: TestClock())
    let broker = ConfirmationBroker(presenter: presenter, clock: clock)
    async let outcome = broker.confirm(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    await clock.waitForSleepers()
    clock.advance(by: .seconds(120))
    #expect(await outcome == .timedOut)
    while presenter.isShowingPanel { await Task.yield() }
    #expect(host.dismissCount == 1 && host.shown[0].answer == nil)
}

@Test("the countdown ticks down each second, stops at zero and when answered", .spec("MCP-22"))
func countdown() async {
    let clock = TestClock()
    let host = FakeHost()
    let presenter = ApprovalPanelPresenter(
        configuration: ApprovalPanelConfiguration(timeout: .seconds(2), armingDelay: .zero), host: host, clock: clock)
    async let answer = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    let model = host.shown[0]
    #expect(model.remaining == .seconds(2) && model.remainingText == "0:02")
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    while model.remaining > .seconds(1) { await Task.yield() }
    #expect(model.remainingText == "0:01")
    #expect(model.remainingAccessibilityText == "Denies automatically in 1 second")
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    while model.remaining > .zero { await Task.yield() }
    #expect(clock.pendingSleepCount == 0)  // stopped at zero; the broker owns the actual timeout
    model.choose(.deny)
    #expect(await answer == .deny)

    let second = ApprovalPanelModel(
        request: deleteRequest, principal: unverifiedClient,
        configuration: ApprovalPanelConfiguration(armingDelay: .zero)
    ) { _ in }
    second.startCountdown(clock: clock)
    await clock.waitForSleepers()
    second.choose(.allowOnce)
    while clock.pendingSleepCount > 0 { await Task.yield() }
    #expect(second.remaining == .seconds(120))
}

@Test("a notification answer settles the panel; a panel answer withdraws the notification", .spec("MCP-23"))
func notificationSecondChannel() async {
    let center = FakeCenter()
    let channel = NotificationChannel(center: center) { _ in }
    let (presenter, host) = makePresenter(notifications: channel)

    async let viaNotification = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    while center.added.isEmpty { await Task.yield() }
    let posted = center.added[0]
    #expect(posted.title == deleteRequest.title && posted.body == deleteRequest.summary)
    // The request has an operation to review, so its notification can only deny.
    #expect(posted.categoryIdentifier == NotificationChannel.reviewCategory)
    #expect(!channel.handleResponse(notificationID: posted.id, actionIdentifier: NotificationChannel.allowAction))
    #expect(channel.handleResponse(notificationID: posted.id, actionIdentifier: NotificationChannel.denyAction))
    #expect(await viaNotification == .deny)
    #expect(!presenter.isShowingPanel && host.dismissCount == 1)
    // A second tap on a stale banner is ignored.
    #expect(!channel.handleResponse(notificationID: posted.id, actionIdentifier: NotificationChannel.allowAction))

    async let viaPanel = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(2)
    while center.added.count < 2 { await Task.yield() }
    host.shown[1].choose(.allowOnce)
    #expect(await viaPanel == .allowOnce)
    #expect(center.removed.contains(center.added[1].id) && channel.pendingApprovalIDs.isEmpty)

    // Even without an operation to show, a reminder only denies: approving happens on the card, where it arms first.
    let plain = ConfirmationRequest(title: "Allow Claude Code to open Tallhorn?", summary: "Opens a window.")
    async let viaBanner = presenter.present(plain, principal: unverifiedClient)
    await host.waitForShown(3)
    while center.added.count < 3 { await Task.yield() }
    #expect(center.added[2].categoryIdentifier == NotificationChannel.reviewCategory)
    #expect(
        !channel.handleResponse(notificationID: center.added[2].id, actionIdentifier: NotificationChannel.allowAction))
    host.shown[2].choose(.allowOnce)
    #expect(await viaBanner == .allowOnce)
}

@Test(
    "a prompt that discards something is approved only in the panel, never from its banner", .spec("MCP-23"),
    .timeLimit(.minutes(1)))
func destructivePromptsNeedThePanel() async {
    let center = FakeCenter()
    let channel = NotificationChannel(center: center) { _ in }
    let (presenter, host) = makePresenter(notifications: channel)
    // Nothing to review, but approving it loses the user's work: the banner's Allow has no arming delay.
    let discard = ConfirmationRequest(
        title: "Allow Claude Code to close “users” and discard your unsaved changes?",
        summary: "Closing discards them.",
        isDestructive: true)
    async let answer = presenter.present(discard, principal: unverifiedClient)
    await host.waitForShown(1)
    while center.added.isEmpty { await Task.yield() }
    #expect(center.added[0].categoryIdentifier == NotificationChannel.reviewCategory)
    #expect(
        !channel.handleResponse(notificationID: center.added[0].id, actionIdentifier: NotificationChannel.allowAction))
    #expect(presenter.isShowingPanel)
    host.shown[0].choose(.deny)
    #expect(await answer == .deny)
}

@Test(
    "the notification is a reminder: posted only once a prompt has waited, and never for one answered sooner",
    .spec("MCP-23"), .timeLimit(.minutes(1)))
func notificationIsAReminder() async {
    let clock = TestClock()
    let center = FakeCenter()
    let host = FakeHost()
    let presenter = ApprovalPanelPresenter(
        configuration: ApprovalPanelConfiguration(armingDelay: .zero, reminderDelay: .seconds(20)), host: host,
        notifications: NotificationChannel(center: center) { _ in }, clock: clock)

    async let first = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    await clock.waitForSleepers()
    clock.advance(by: .seconds(19))
    for _ in 0..<20 { await Task.yield() }
    #expect(center.added.isEmpty)  // the card alone, at first: a banner would cover it
    clock.advance(by: .seconds(1))
    while center.added.isEmpty { await Task.yield() }
    #expect(center.added[0].title == deleteRequest.title)
    host.shown[0].choose(.deny)
    #expect(await first == .deny)

    async let second = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(2)
    host.shown[1].choose(.deny)  // answered within the delay
    #expect(await second == .deny)
    clock.advance(by: .seconds(30))
    for _ in 0..<20 { await Task.yield() }
    #expect(center.added.count == 1)

    // Cancelled within the delay (the broker's timeout, the client gone): no reminder either.
    let third = Task { await presenter.present(deleteRequest, principal: unverifiedClient) }
    await host.waitForShown(3)
    third.cancel()
    #expect(await third.value == .deny)
    clock.advance(by: .seconds(30))
    for _ in 0..<20 { await Task.yield() }
    #expect(center.added.count == 1 && !presenter.isShowingPanel)
}

@Test("a prompt answered before its notification is posted never posts one", .spec("MCP-23"))
func noStaleNotification() async {
    let center = FakeCenter()
    let (presenter, host) = makePresenter(notifications: NotificationChannel(center: center) { _ in })
    async let answer = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    host.shown[0].choose(.deny)  // synchronously, before the posting Task runs
    #expect(await answer == .deny)
    for _ in 0..<20 { await Task.yield() }
    #expect(center.added.isEmpty)
}

@Test("choices map to answers and read as native button titles")
func choiceTitles() {
    #expect(ApprovalChoice.deny.answer == .deny && ApprovalChoice.deny.title == "Deny")
    #expect(ApprovalChoice.allowOnce.answer == .allowOnce && ApprovalChoice.allowOnce.title == "Allow Once")
    #expect(ApprovalChoice.allowForSession.answer == .allowForSession)
    #expect(ApprovalChoice.allowForSession.title == "Allow for This Session")
    #expect(ApprovalChoice.allowTemporarily(.seconds(900)).title == "Allow This Client for 15 Minutes")
    #expect(ApprovalChoice.allowTemporarily(.seconds(30)).title == "Allow This Client for 1 Minute")
    #expect(ApprovalChoice.allowTemporarily(.seconds(60)).answer == .allowFor(.seconds(60)))
}

@Test("the model names the client with its version and uses generic default labels")
func modelDefaults() {
    let model = ApprovalPanelModel(request: deleteRequest, principal: unverifiedClient) { _ in }
    #expect(model.clientName == "Claude Code 2.1")
    #expect(ApprovalPanelModel(request: deleteRequest, principal: verifiedClient) { _ in }.clientName == "Helper")
    let configuration = ApprovalPanelConfiguration()
    #expect(configuration.windowTitle == "Approval Request" && configuration.subjectLabel == "Target")
    #expect(configuration.locationLabel == "Location" && configuration.impactLabel == "Estimated Effect")
    #expect(configuration.timeout == .seconds(120) && configuration.identifiers == .init())
    let custom = ApprovalPanelConfiguration(
        windowTitle: "Agent Request", subjectLabel: "Connection", locationLabel: "Namespace",
        impactLabel: "Affected", identifiers: .init(panel: "p", deny: "d", allowOnce: "a"))
    #expect(custom.subjectLabel == "Connection" && custom.identifiers.deny == "d")
}

@Test(
    "a new panel ignores approving clicks for a moment, so a double-click can't approve the next prompt",
    .spec("MCP-21"))
func armingDelay() async {
    let clock = TestClock()
    let host = FakeHost()
    let presenter = ApprovalPanelPresenter(host: host, clock: clock)
    async let answer = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(1)
    let model = presenter.currentModel
    #expect(model?.isArmed == false)
    model?.choose(.allowOnce)
    #expect(model?.answer == nil)
    await clock.waitForSleepers(count: 2)  // the countdown and the arming delay
    clock.advance(by: .milliseconds(600))
    for _ in 0..<10_000 where model?.isArmed == false { await Task.yield() }
    #expect(model?.isArmed == true)
    model?.choose(.allowOnce)
    #expect(await answer == .allowOnce)

    async let denied = presenter.present(deleteRequest, principal: unverifiedClient)
    await host.waitForShown(2)
    presenter.currentModel?.choose(.deny)  // Deny always works
    #expect(await denied == .deny)
}
