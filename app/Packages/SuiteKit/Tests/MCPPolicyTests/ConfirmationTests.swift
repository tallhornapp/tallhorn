import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

/// A presenter the test answers by hand. It ignores cancellation on purpose, so tests can prove
/// that late answers are discarded.
final class ScriptedPresenter: ConfirmationPresenter {
    private struct Prompt {
        var request: ConfirmationRequest
        var continuation: CheckedContinuation<ConfirmationAnswer, Never>?
    }

    private let prompts = Mutex<[Prompt]>([])
    private let automatic: ConfirmationAnswer?

    init(automatic: ConfirmationAnswer? = nil) { self.automatic = automatic }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        if let automatic {
            prompts.withLock { $0.append(Prompt(request: request)) }
            return automatic
        }
        return await withCheckedContinuation { continuation in
            prompts.withLock { $0.append(Prompt(request: request, continuation: continuation)) }
        }
    }

    var presented: [ConfirmationRequest] { prompts.withLock { $0.map(\.request) } }

    func waitForPrompts(_ count: Int) async {
        while prompts.withLock({ $0.count }) < count { await Task.yield() }
    }

    func answer(_ index: Int, _ answer: ConfirmationAnswer) {
        let continuation = prompts.withLock { $0[index].continuation.take() }
        continuation?.resume(returning: answer)
    }
}

private let principal = Principal(clientName: "Claude Code", transport: "http", credentialID: "t", sessionID: "s")
private let deleteRequest = ConfirmationRequest(
    title: "Allow Claude Code to delete 3 items?", summary: "prod · db.orders", detail: #"{"status":"x"}"#,
    grantScope: "write:c1", grantOptions: [.timed(.seconds(900)), .session])

@Test("an explicit allow approves; deny rejects", .spec("MCP-21"))
func allowAndDeny() async {
    let presenter = ScriptedPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    async let first = broker.confirm(deleteRequest, principal: principal)
    await presenter.waitForPrompts(1)
    #expect(await broker.isPresenting)
    presenter.answer(0, .allowFor(.seconds(900)))
    #expect(await first == .approved(.allowFor(.seconds(900))))

    async let second = broker.confirm(deleteRequest, principal: principal)
    await presenter.waitForPrompts(2)
    presenter.answer(1, .deny)
    #expect(await second == .rejected)
    #expect(await broker.pendingCount == 0)
    #expect(await !broker.isPresenting)
}

@Test("no answer within 120 s is a timeout, and a late answer is ignored", .spec("MCP-22"))
func timeoutFailsClosed() async {
    let presenter = ScriptedPresenter()
    let clock = TestClock()
    let broker = ConfirmationBroker(presenter: presenter, clock: clock)
    #expect(await broker.timeout == .seconds(120))
    async let outcome = broker.confirm(deleteRequest, principal: principal)
    await presenter.waitForPrompts(1)
    await clock.waitForSleepers()
    clock.advance(by: .seconds(119))
    #expect(await broker.isPresenting)
    clock.advance(by: .seconds(1))
    #expect(await outcome == .timedOut)
    presenter.answer(0, .allowOnce)
    #expect(await broker.pendingCount == 0)
}

@Test("identical pending requests share one prompt; others wait their turn", .spec("MCP-23"))
func coalescingAndQueueing() async {
    let presenter = ScriptedPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    let other = ConfirmationRequest(title: "Allow insert?", summary: "dev · db.logs")
    async let a = broker.confirm(deleteRequest, principal: principal)
    await presenter.waitForPrompts(1)
    async let b = broker.confirm(deleteRequest, principal: principal)
    async let c = broker.confirm(other, principal: principal)
    while await broker.pendingCount < 2 { await Task.yield() }
    #expect(presenter.presented.count == 1)
    presenter.answer(0, .allowOnce)
    #expect(await a == .approved(.allowOnce))
    #expect(await b == .approved(.allowOnce))
    await presenter.waitForPrompts(2)
    #expect(presenter.presented.last == other)
    presenter.answer(1, .deny)
    #expect(await c == .rejected)
}

@Test("a cancelled caller gets .cancelled; the prompt is withdrawn once nobody waits")
func cancellation() async {
    let presenter = ScriptedPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    let showing = Task { await broker.confirm(deleteRequest, principal: principal) }
    await presenter.waitForPrompts(1)
    let queued = Task { await broker.confirm(ConfirmationRequest(title: "q", summary: "s"), principal: principal) }
    while await broker.pendingCount < 2 { await Task.yield() }
    queued.cancel()
    #expect(await queued.value == .cancelled)
    #expect(await broker.pendingCount == 1)
    showing.cancel()
    #expect(await showing.value == .cancelled)
    while await broker.isPresenting { await Task.yield() }
    presenter.answer(0, .allowOnce)
    #expect(presenter.presented.count == 1)

    let early = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await broker.confirm(deleteRequest, principal: principal)
    }
    #expect(await early.value == .cancelled)
}

@Test("requests default to no grants and a coalescing key over their content")
func confirmationRequests() {
    let plain = ConfirmationRequest(title: "t", summary: "s", grantOptions: [.session])
    #expect(plain.grantOptions.isEmpty && plain.waitingMessage == "Waiting for approval…")
    #expect(plain.coalescingKey != ConfirmationRequest(title: "t", summary: "s", detail: "d").coalescingKey)
}

@Test("requests that don't coalesce each get their own prompt and answer", .spec("MCP-23"))
func nonCoalescingRequests() async {
    let presenter = ScriptedPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    let write = ConfirmationRequest(title: "Allow delete?", summary: "dev · db.orders", coalesces: false)
    #expect(write.coalescingKey == nil)
    async let a = broker.confirm(write, principal: principal)
    await presenter.waitForPrompts(1)
    async let b = broker.confirm(write, principal: principal)
    while await broker.pendingCount < 2 { await Task.yield() }
    presenter.answer(0, .allowOnce)
    #expect(await a == .approved(.allowOnce))
    await presenter.waitForPrompts(2)
    presenter.answer(1, .deny)
    #expect(await b == .rejected)
}

@Test("structured context is optional, part of the coalescing key, and exposes the offered grants", .spec("MCP-21"))
func confirmationRequestContext() {
    let plain = ConfirmationRequest(title: "t", summary: "s")
    #expect(plain.subject == nil && plain.subjectTag == nil && plain.location == nil && plain.impact == nil)
    #expect(plain.timedGrant == nil && !plain.offersSessionGrant)

    let tag = ConfirmationRequest.Tag("Production", tone: .critical)
    let rich = ConfirmationRequest(
        title: "t", summary: "s", grantScope: "g", grantOptions: [.session, .timed(.seconds(900))],
        subject: "Orders", subjectTag: tag, location: "shop.orders", impact: "About 12 items")
    #expect(rich.timedGrant == .seconds(900) && rich.offersSessionGrant)
    #expect(ConfirmationRequest.Tag("Dev").tone == .neutral)
    #expect(rich.coalescingKey != plain.coalescingKey)
    var otherImpact = rich
    otherImpact.impact = "About 13 items"
    #expect(otherImpact.coalescingKey != rich.coalescingKey)
    var otherTag = rich
    otherTag.subjectTag = ConfirmationRequest.Tag("Staging", tone: .custom(red: 1, green: 0.5, blue: 0))
    #expect(otherTag.coalescingKey != rich.coalescingKey)
}
