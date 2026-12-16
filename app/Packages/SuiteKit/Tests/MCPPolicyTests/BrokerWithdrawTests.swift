import Foundation
import MCPPolicy
import SuiteTestSupport
import Synchronization
import Testing

private func client(credential: String) -> Principal {
    Principal(clientName: "Claude Code", clientVersion: "1.0", transport: "http", credentialID: credential)
}

private func write(_ title: String) -> ConfirmationRequest {
    ConfirmationRequest(title: title, summary: "s", detail: title, coalesces: false)
}

/// Holds every prompt until the test answers; a prompt the broker stops waiting for is dismissed, as the panel is.
private final class HoldingPresenter: ConfirmationPresenter {
    private struct State {
        var shown: [String] = []
        var waiting: [CheckedContinuation<ConfirmationAnswer, Never>] = []
    }

    private let state = Mutex(State())
    var shown: [String] { state.withLock { $0.shown } }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Shown and waiting together, and never waiting once cancelled (nothing would answer it).
                let cancelled = state.withLock { state -> Bool in
                    state.shown.append(request.title)
                    if Task.isCancelled { return true }
                    state.waiting.append(continuation)
                    return false
                }
                if cancelled { continuation.resume(returning: .deny) }
            }
        } onCancel: {
            self.answer(.deny)
        }
    }

    func answer(_ answer: ConfirmationAnswer) {
        let waiting = state.withLock { state in
            defer { state.waiting.removeAll() }
            return state.waiting
        }
        waiting.forEach { $0.resume(returning: answer) }
    }
}

/// Waits while `condition` holds; the test's time limit ends it by throwing.
private func waitWhile(_ condition: () async -> Bool) async throws {
    while await condition() {
        try Task.checkCancellation()
        await Task.yield()
    }
}

@Test(
    "withdrawing a client's prompts cancels the one shown and its queued ones, and others keep their place",
    .spec("MCP-24"), .timeLimit(.minutes(1)))
func withdrawingAClientsPrompts() async throws {
    let presenter = HoldingPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    let lockedOut = client(credential: "locked")
    async let shown = broker.confirm(write("shown"), principal: lockedOut)
    try await waitWhile { presenter.shown.isEmpty }
    async let queued = broker.confirm(write("queued"), principal: lockedOut)
    async let other = broker.confirm(write("other"), principal: client(credential: "other"))
    try await waitWhile { await broker.pendingCount < 3 }

    // Nobody else's prompts are touched.
    await broker.withdrawAll(principalKey: client(credential: "nobody").key)
    #expect(await broker.pendingCount == 3)

    await broker.withdrawAll(principalKey: lockedOut.key)
    #expect(await shown == .cancelled)
    #expect(await queued == .cancelled)
    try await waitWhile { presenter.shown.count < 2 }
    #expect(presenter.shown == ["shown", "other"])
    #expect(await broker.pendingConfirmations.map(\.request.title) == ["other"])
    presenter.answer(.allowOnce)
    #expect(await other == .approved(.allowOnce))
    #expect(await broker.pendingCount == 0)
}

/// Withdraws a principal's prompts from inside the broker's own turn, the moment its prompt is picked to be shown:
/// before the task that shows it has started.
private final class WithdrawWhenPicked: Sendable {
    private let state = Mutex<(broker: ConfirmationBroker<TestClock>?, done: Bool)>((nil, false))

    func arm(_ broker: ConfirmationBroker<TestClock>) { state.withLock { $0 = (broker, false) } }

    func pendingChanged(_ list: [PendingConfirmation], withdrawing principal: Principal) {
        guard list.first?.principal.key == principal.key else { return }
        let broker = state.withLock { state -> ConfirmationBroker<TestClock>? in
            defer { state.done = true }
            return state.done ? nil : state.broker
        }
        // The list is published on the broker, so this runs in its turn.
        broker?.assumeIsolated { $0.withdrawAll(principalKey: principal.key) }
    }
}

@Test(
    "a prompt withdrawn just before it's shown is never shown, and the next one is", .spec("MCP-24"),
    .timeLimit(.minutes(1)))
func withdrawnBeforeShown() async throws {
    let presenter = HoldingPresenter()
    let hook = WithdrawWhenPicked()
    let lockedOut = client(credential: "locked")
    let broker = ConfirmationBroker(
        presenter: presenter, clock: TestClock(),
        onPendingChange: { hook.pendingChanged($0, withdrawing: lockedOut) })
    hook.arm(broker)
    async let first = broker.confirm(write("first"), principal: client(credential: "a"))
    try await waitWhile { presenter.shown.isEmpty }
    async let withdrawn = broker.confirm(write("withdrawn"), principal: lockedOut)
    try await waitWhile { await broker.pendingCount < 2 }
    async let last = broker.confirm(write("last"), principal: client(credential: "b"))
    try await waitWhile { await broker.pendingCount < 3 }

    // Answering the first picks the locked-out client's prompt, which is withdrawn before it can show.
    presenter.answer(.allowOnce)
    #expect(await first == .approved(.allowOnce))
    #expect(await withdrawn == .cancelled)
    try await waitWhile { presenter.shown.count < 2 }
    #expect(presenter.shown == ["first", "last"])
    presenter.answer(.deny)
    #expect(await last == .rejected)
    #expect(await broker.pendingCount == 0)
}

@Test(
    "a prompt whose client is locked out by the time it's queued is never shown", .spec("MCP-24"),
    .timeLimit(.minutes(1)))
func refusedWhenQueued() async throws {
    let presenter = HoldingPresenter()
    let broker = ConfirmationBroker(presenter: presenter, clock: TestClock())
    let lockedOut = Mutex(false)
    let principal = client(credential: "locked")
    // The client is locked out after its own check but before the request reaches the broker.
    lockedOut.withLock { $0 = true }
    let outcome = await broker.confirm(write("late"), principal: principal, refused: { lockedOut.withLock { $0 } })
    #expect(outcome == .cancelled)
    #expect(presenter.shown.isEmpty)
    #expect(await broker.pendingCount == 0)
}
