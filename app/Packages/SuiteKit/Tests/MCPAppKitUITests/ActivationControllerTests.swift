import AppKit
import MCPAppKitUI
import SuiteTestSupport
import Testing

/// An application whose activation the test scripts: it becomes active on the Nth request.
private final class FakeApplication: ActivatableApplication {
    var isActive = false
    var activationPolicy: NSApplication.ActivationPolicy = .accessory
    var activatesOnRequest: Int? = 1
    private(set) var requests: [String] = []
    private(set) var policies: [NSApplication.ActivationPolicy] = []

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        activationPolicy = policy
        policies.append(policy)
        return true
    }

    func requestActivation() { record("activate") }
    func requestActivationFallback() { record("fallback") }

    private func record(_ kind: String) {
        requests.append(kind)
        if requests.count == activatesOnRequest { isActive = true }
    }
}

private func makeController(
    _ app: FakeApplication, clock: TestClock, typing: @escaping () -> Bool = { false },
    panelOpen: @escaping () -> Bool = { false }
) -> ActivationController {
    ActivationController(
        application: app, clock: clock, isUserTyping: typing, isApprovalPanelOpen: panelOpen)
}

/// Runs `activate()` while advancing the clock past each settle delay.
private func activate(_ controller: ActivationController, clock: TestClock) async -> ActivationResult {
    let task = Task { await controller.activate() }
    for _ in 0..<2 {
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(150))
    }
    return await task.value
}

@Test("activation promotes an accessory app and reports success", .spec("MCP-38"))
func activatesAndPromotes() async {
    let app = FakeApplication()
    let clock = TestClock()
    let controller = makeController(app, clock: clock)
    let task = Task { await controller.activate() }
    await clock.waitForSleepers()
    clock.advance(by: .milliseconds(150))
    let result = await task.value
    #expect(result == .activated && result.isActive)
    #expect(app.activationPolicy == .regular && app.requests == ["activate"])
    #expect(await controller.activate() == .alreadyActive)
}

@Test("a declined first request retries once, then reports declined", .spec("MCP-38"))
func fallbackThenDeclined() async {
    let app = FakeApplication()
    app.activatesOnRequest = 2
    let clock = TestClock()
    #expect(await activate(makeController(app, clock: clock), clock: clock) == .activated)
    #expect(app.requests == ["activate", "fallback"])

    let stubborn = FakeApplication()
    stubborn.activatesOnRequest = nil
    let result = await activate(makeController(stubborn, clock: clock), clock: clock)
    #expect(result == .declined && !result.isActive)
}

@Test("never activates while the user types or an approval panel is open", .spec("MCP-38"))
func suppression() async {
    let app = FakeApplication()
    let clock = TestClock()
    #expect(await makeController(app, clock: clock, typing: { true }).activate() == .suppressedWhileTyping)
    #expect(await makeController(app, clock: clock, panelOpen: { true }).activate() == .suppressedByApprovalPanel)
    #expect(app.requests.isEmpty && app.policies.isEmpty)
}

@Test("attempts are throttled to one per 3 seconds", .spec("MCP-38"))
func throttle() async {
    let app = FakeApplication()
    app.activatesOnRequest = nil
    let clock = TestClock()
    let controller = makeController(app, clock: clock)
    #expect(await activate(controller, clock: clock) == .declined)  // 300 ms of settling elapse
    clock.advance(by: .seconds(2))
    #expect(await controller.activate() == .throttled)
    clock.advance(by: .milliseconds(700))
    #expect(await activate(controller, clock: clock) == .declined)
    #expect(app.requests.count == 4)
}

@Test("a cancelled activation still reports the app's state")
func cancelledSettle() async {
    let app = FakeApplication()
    app.activatesOnRequest = nil
    let clock = TestClock()
    let controller = makeController(app, clock: clock)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await controller.activate()
    }
    #expect(await task.value == .declined)
}

@Test("background launches switch between accessory and regular", .spec("MCP-38"))
func activationPolicySwitching() {
    let app = FakeApplication()
    app.activationPolicy = .regular
    let controller = makeController(app, clock: TestClock())
    #expect(controller.promoteToRegular() && app.policies.isEmpty)
    #expect(controller.enterBackground() && app.activationPolicy == .accessory)
    #expect(controller.promoteToRegular() && app.policies == [.accessory, .regular])
}

@Test("the system application reflects NSApplication")
func systemApplication() {
    let system = SystemApplication()
    #expect(system.isActive == NSApplication.shared.isActive)
    #expect(system.activationPolicy == NSApplication.shared.activationPolicy())
    // Re-applying the current policy leaves the test runner as it was (a bundle-less runner is
    // `.prohibited`, which AppKit refuses to "change" to, so only the resulting state is asserted).
    let policy = system.activationPolicy
    system.setActivationPolicy(policy)
    #expect(system.activationPolicy == policy)
}
