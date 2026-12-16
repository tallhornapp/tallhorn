import Foundation
import MCPCore
import MCPPolicy
import MCPWire
import SuiteTestSupport
import Synchronization
import Testing

/// Decides by tool name: `read` → allow with redaction, `write` → confirm, anything else → deny.
private struct NamePolicy: PolicyEngine {
    func decide(_ call: ToolCall, principal: Principal) async -> PolicyDecision {
        switch call.definition.name {
        case "read":
            .allow(redactor: Redactor(patterns: ["*secret*"]))
        case "write":
            .confirm(
                ConfirmationRequest(
                    title: "Allow \(principal.clientName) to write?", summary: "db.coll", grantScope: "write",
                    grantOptions: [.timed(.seconds(900))], waitingMessage: "Waiting for approval in the app…"))
        default:
            .deny(code: .denied, message: "Agents can't use \(call.definition.name) on this connection.")
        }
    }
}

private final class Calls: Sendable {
    private let names = Mutex<[String]>([])
    func record(_ name: String) { names.withLock { $0.append(name) } }
    var all: [String] { names.withLock { $0 } }
}

private struct Fixture {
    let clock: TestClock
    let presenter: ScriptedPresenter
    let interceptor: PolicyInterceptor<TestClock>
    let calls = Calls()
    let lockedOut = Calls()

    init(presenter: ScriptedPresenter = ScriptedPresenter(), callLimit: Int? = nil) {
        let clock = TestClock()
        self.clock = clock
        self.presenter = presenter
        let lockedOut = self.lockedOut
        interceptor = PolicyInterceptor(
            engine: NamePolicy(), lockout: DenialLockout(clock: clock), ledger: ApprovalLedger(clock: clock),
            broker: ConfirmationBroker(presenter: presenter, clock: clock),
            callLimiter: callLimit.map { RateLimiter(limit: $0, per: .seconds(60), clock: clock) },
            onLockout: { lockedOut.record($0.clientName) })
    }

    func call(_ name: String, progress: MCPCore.ProgressReporter = .disabled) async -> (ToolResult, RequestAnnotations)
    {
        let annotations = RequestAnnotations()
        let context = ToolContext(
            requestID: .int(1), toolName: name, protocolVersion: .july2026, client: ClientInfo(name: "Zed"),
            connection: ConnectionContext(transport: "http", credentialID: "t"), progress: progress,
            annotations: annotations)
        let call = ToolCall(definition: ToolDefinition(name: name, description: "d"), arguments: [:])
        let calls = self.calls
        let result = await interceptor.intercept(call, context: context) { call, _ in
            calls.record(call.definition.name)
            return .structured(["secretKey": "abc", "value": 1])
        }
        return (result, annotations)
    }
}

@Test("allowed calls run and their results are redacted", .spec("MCP-34"))
func allowedCallsAreRedacted() async {
    let fixture = Fixture()
    let (result, annotations) = await fixture.call("read")
    #expect(fixture.calls.all == ["read"])
    #expect(result.structuredContent == ["secretKey": "[redacted]", "value": 1])
    #expect(annotations[PolicyVerdictKey.self] == .allowed)
    #expect(annotations[RedactorKey.self]?.patterns.map(\.pattern) == ["*secret*"])
}

@Test("denied calls never reach the tool")
func deniedCalls() async {
    let fixture = Fixture()
    let (result, annotations) = await fixture.call("drop")
    #expect(fixture.calls.all.isEmpty)
    #expect(result.errorCode == .denied)
    #expect(result.content.first?.text == "denied: Agents can't use drop on this connection.")
    #expect(annotations[PolicyVerdictKey.self] == .deniedByPolicy)
}

@Test("confirmed calls wait for approval, report progress, and a timed grant skips the next prompt", .spec("MCP-21"))
func confirmationFlow() async {
    let fixture = Fixture()
    let progress = Progress()
    async let first = fixture.call("write", progress: MCPCore.ProgressReporter(token: "p", emit: progress.emit))
    await fixture.presenter.waitForPrompts(1)
    #expect(fixture.presenter.presented.first?.title == "Allow Zed to write?")
    #expect(fixture.calls.all.isEmpty)
    fixture.presenter.answer(0, .allowFor(.seconds(900)))
    let (result, annotations) = await first
    #expect(result.isError == false)
    #expect(annotations[PolicyVerdictKey.self] == .confirmed)
    #expect(progress.messages == ["Waiting for approval in the app…"])

    let (again, againAnnotations) = await fixture.call("write")
    #expect(!again.isError && againAnnotations[PolicyVerdictKey.self] == .confirmed)
    #expect(fixture.presenter.presented.count == 1)
    #expect(fixture.calls.all == ["write", "write"])
}

@Test("rejections, timeouts and cancellations all fail closed", .spec("MCP-22"))
func failClosed() async {
    let fixture = Fixture()
    async let rejected = fixture.call("write")
    await fixture.presenter.waitForPrompts(1)
    fixture.presenter.answer(0, .deny)
    let (rejection, rejectionNotes) = await rejected
    #expect(rejection.errorCode == .userRejected && rejectionNotes[PolicyVerdictKey.self] == .rejectedByUser)

    async let timedOut = fixture.call("write")
    await fixture.presenter.waitForPrompts(2)
    await fixture.clock.waitForSleepers()
    fixture.clock.advance(by: .seconds(120))
    let (timeout, timeoutNotes) = await timedOut
    #expect(timeout.errorCode == .timeout && timeoutNotes[PolicyVerdictKey.self] == .timeout)

    let cancelled = Task { await fixture.call("write") }
    await fixture.presenter.waitForPrompts(3)
    cancelled.cancel()
    let (cancellation, cancellationNotes) = await cancelled.value
    #expect(cancellation.errorCode == .cancelled)
    // The client went away; the user refused nothing (LC4).
    #expect(cancellationNotes[PolicyVerdictKey.self] == .cancelled)
    #expect(fixture.calls.all.isEmpty)
}

@Test("a client with more than 5 denials in a minute is locked out, even for allowed tools", .spec("MCP-24"))
func lockoutAfterDenials() async {
    let fixture = Fixture(presenter: ScriptedPresenter(automatic: .deny))
    for _ in 0..<5 { _ = await fixture.call("drop") }
    #expect(fixture.lockedOut.all.isEmpty)
    _ = await fixture.call("write")
    #expect(fixture.lockedOut.all == ["Zed"])
    let (locked, notes) = await fixture.call("read")
    #expect(locked.errorCode == .limitExceeded)
    #expect(locked.errorMessage?.contains("5 minute(s)") == true)
    #expect(notes[PolicyVerdictKey.self] == .deniedByPolicy)
    fixture.clock.advance(by: .seconds(301))
    #expect(await fixture.call("read").0.isError == false)
}

@Test("the optional call limiter caps calls per principal")
func callLimiter() async {
    let fixture = Fixture(callLimit: 2)
    #expect(await fixture.call("read").0.isError == false)
    #expect(await fixture.call("read").0.isError == false)
    #expect(await fixture.call("read").0.errorCode == .limitExceeded)
    fixture.clock.advance(by: .seconds(60))
    #expect(await fixture.call("read").0.isError == false)
}

private final class Progress: Sendable {
    private let received = Mutex<[String]>([])
    var messages: [String] { received.withLock { $0 } }
    var emit: @Sendable (JSONRPCMessage) async -> Void {
        { message in
            if let text = message.params?["message"]?.stringValue { self.received.withLock { $0.append(text) } }
        }
    }
}
