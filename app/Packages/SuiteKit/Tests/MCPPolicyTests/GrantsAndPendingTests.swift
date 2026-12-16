import Foundation
import MCPCore
import MCPPolicy
import SuiteTestSupport
import Synchronization
import Testing

private func stateless(_ name: String, version: String? = "1.0") -> Principal {
    Principal(clientName: name, clientVersion: version, transport: "http", credentialID: "token")
}

// MARK: - Session grants without a session (M6)

@Test("a stateless client's session grant expires, and other clients with the token don't get it", .spec("MCP-37"))
func sessionlessGrantsExpireAndStayWithTheirClient() {
    let clock = TestClock()
    let ledger = ApprovalLedger(clock: clock)
    let claude = stateless("Claude Code")
    ledger.record(.allowForSession, principal: claude, scope: "run-queries:prod")
    #expect(ledger.isGranted(claude, scope: "run-queries:prod"))
    // Same credential (same `Principal.key`), another client: asked for itself.
    #expect(claude.key == stateless("Cursor").key)
    #expect(!ledger.isGranted(stateless("Cursor"), scope: "run-queries:prod"))
    #expect(!ledger.isGranted(stateless("Claude Code", version: "2.0"), scope: "run-queries:prod"))

    clock.advance(by: ledger.sessionlessGrantDuration - .seconds(1))
    #expect(ledger.isGranted(claude, scope: "run-queries:prod"))
    clock.advance(by: .seconds(1))
    #expect(!ledger.isGranted(claude, scope: "run-queries:prod"))
    #expect(ledger.activeGrants.isEmpty)
}

@Test("revoking every grant ends stateless grants at once (a new token)", .spec("MCP-37", "MCP-13"))
func revokeAllEndsSessionlessGrants() {
    let ledger = ApprovalLedger(clock: TestClock(), sessionlessGrantDuration: .seconds(3600))
    let claude = stateless("Claude Code")
    ledger.grantForSession(claude, scope: "run-queries:prod")
    ledger.grant(claude, scope: "insert:dev", for: .seconds(900))
    #expect(ledger.activeGrants.count == 2)
    ledger.revokeAll()
    #expect(!ledger.isGranted(claude, scope: "run-queries:prod") && !ledger.isGranted(claude, scope: "insert:dev"))
}

@Test("legacy sessions keep their own grants side by side", .spec("MCP-37"))
func sessionGrantsPerSession() {
    let ledger = ApprovalLedger(clock: TestClock())
    var first = stateless("Zed")
    first.sessionID = "s1"
    var second = first
    second.sessionID = "s2"
    ledger.grantForSession(first, scope: "run")
    ledger.grantForSession(second, scope: "run")
    ledger.endSession("s1")
    #expect(!ledger.isGranted(first, scope: "run"))
    #expect(ledger.isGranted(second, scope: "run"))
    // A timed grant belongs to the session that earned it, not to every session on the token.
    ledger.grant(second, scope: "insert", for: .seconds(60))
    #expect(!ledger.isGranted(first, scope: "insert"))
}

// MARK: - Requests waiting for approval (LC5)

private final class Snapshots: Sendable {
    private let lists = Mutex<[[PendingConfirmation]]>([])
    var all: [[PendingConfirmation]] { lists.withLock { $0 } }
    var last: [PendingConfirmation] { all.last ?? [] }
    func append(_ list: [PendingConfirmation]) { lists.withLock { $0.append(list) } }
}

/// Holds every prompt until the test answers the one on screen.
private final class HoldingPresenter: ConfirmationPresenter {
    private let waiting = Mutex<[CheckedContinuation<ConfirmationAnswer, Never>]>([])
    var count: Int { waiting.withLock { $0.count } }

    func present(_ request: ConfirmationRequest, principal: Principal) async -> ConfirmationAnswer {
        await withCheckedContinuation { continuation in waiting.withLock { $0.append(continuation) } }
    }

    func answerFirst(_ answer: ConfirmationAnswer) {
        let first = waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        first?.resume(returning: answer)
    }
}

private func write(_ title: String) -> ConfirmationRequest {
    ConfirmationRequest(title: title, summary: "s", detail: title, coalesces: false)
}

@Test(
    "every request waiting for approval is listed, queued ones too, in order", .spec("MCP-42", "UI-07"),
    .timeLimit(.minutes(1)))
func pendingListIncludesQueued() async {
    let presenter = HoldingPresenter()
    let snapshots = Snapshots()
    let broker = ConfirmationBroker(
        presenter: presenter, clock: TestClock(), now: { Date(timeIntervalSince1970: 1_000) },
        onPendingChange: { snapshots.append($0) })
    let principal = stateless("Claude Code")
    async let first = broker.confirm(write("first"), principal: principal)
    async let second = broker.confirm(write("second"), principal: principal)
    async let third = broker.confirm(write("third"), principal: principal)
    while snapshots.last.count < 3 { await Task.yield() }
    #expect(await broker.pendingConfirmations.count == 3)
    #expect(Set(snapshots.last.map(\.request.title)) == ["first", "second", "third"])
    #expect(snapshots.last.allSatisfy { $0.since == Date(timeIntervalSince1970: 1_000) })
    #expect(Set(snapshots.last.map(\.id)).count == 3)

    while presenter.count == 0 { await Task.yield() }
    presenter.answerFirst(.allowOnce)
    while snapshots.last.count != 2 { await Task.yield() }
    while presenter.count == 0 { await Task.yield() }
    presenter.answerFirst(.deny)
    while presenter.count == 0 { await Task.yield() }
    presenter.answerFirst(.deny)
    let outcomes = await [first, second, third]
    #expect(outcomes.filter { $0 == .approved(.allowOnce) }.count == 1)
    #expect(snapshots.last.isEmpty)
}

@Test("a queued request whose client goes away leaves the list", .spec("MCP-42"), .timeLimit(.minutes(1)))
func cancelledQueuedRequestLeavesTheList() async {
    let presenter = HoldingPresenter()
    let snapshots = Snapshots()
    let broker = ConfirmationBroker(
        presenter: presenter, clock: TestClock(), onPendingChange: { snapshots.append($0) })
    let principal = stateless("Claude Code")
    async let shown = broker.confirm(write("shown"), principal: principal)
    while presenter.count == 0 { await Task.yield() }
    let queued = Task { await broker.confirm(write("queued"), principal: principal) }
    while snapshots.last.count < 2 { await Task.yield() }
    queued.cancel()
    #expect(await queued.value == .cancelled)
    while snapshots.last.count != 1 { await Task.yield() }
    #expect(snapshots.last.first?.request.title == "shown")
    presenter.answerFirst(.deny)
    #expect(await shown == .rejected)
}

// MARK: - What the panel draws (H19)

@Test("a request's display copy caps stacked marks and shows invisible characters", .spec("MCP-21"))
func displayCopy() {
    let marks = String(repeating: "\u{0301}", count: 300)
    let request = ConfirmationRequest(
        title: "Allow C\(marks)laude to delete 3 documents?", summary: "Writer · shop.u\(marks)sers",
        detail: "db.getCollection(\"u\u{202E}sers\").deleteMany({})", grantScope: "g", grantOptions: [.session],
        subject: "Writer", subjectTag: ConfirmationRequest.Tag("Prod\(marks)", tone: .critical),
        subjectLabel: "Dashboard", location: "shop.u\(marks)sers\nnext", impact: "About 3 documents")
    let shown = request.forDisplay
    for text in [shown.title, shown.summary, shown.location ?? "", shown.subjectTag?.text ?? ""] {
        // The longest run of scalars that are combining marks.
        let run = text.unicodeScalars.reduce(into: (current: 0, longest: 0)) { run, scalar in
            run.current = scalar.properties.generalCategory == .nonspacingMark ? run.current + 1 : 0
            run.longest = max(run.longest, run.current)
        }
        #expect(run.longest == DisplayText.maxMarksPerCharacter, "\(text)")
    }
    #expect(shown.location == "shop.u\u{0301}\u{0301}\u{0301}sers next")
    #expect(shown.detail == "db.getCollection(\"u‹U+202E›sers\").deleteMany({})")
    #expect(shown.subjectTag?.tone == .critical && shown.grantOptions == [.session] && shown.grantScope == "g")
    #expect(shown.impact == "About 3 documents" && shown.subject == "Writer" && shown.subjectLabel == "Dashboard")
    // What runs and what coalesces is the original; only drawing uses the copy.
    #expect((request.location?.unicodeScalars.count ?? 0) > 300)
}

@Test(
    "a waiting prompt's title is drawn without preparing its operation; only harmless prompts approve from a banner",
    .spec("MCP-21", "MCP-23"))
func titlesAndBannerApproval() {
    let marks = String(repeating: "\u{0301}", count: 300)
    let operation = String(repeating: "x", count: 100_000) + "\u{202E}"
    let write = ConfirmationRequest(title: "Allow C\(marks)laude to write?", summary: "s", detail: operation)
    #expect(write.displayTitle == write.forDisplay.title)
    #expect(write.displayTitle.hasPrefix("Allow C\u{0301}\u{0301}\u{0301}laude"))
    #expect(!write.allowsNotificationApproval)  // an operation to review
    let close = ConfirmationRequest(title: "Close and discard?", summary: "s", isDestructive: true)
    #expect(!close.allowsNotificationApproval && close.forDisplay.isDestructive)
    #expect(ConfirmationRequest(title: "Open Tallhorn?", summary: "s").allowsNotificationApproval)
    // Two that read alike never share one answer when allowing them discards something.
    #expect(close.coalesces && close.coalescingKey == nil)
    #expect(ConfirmationRequest(title: "Open Tallhorn?", summary: "s").coalescingKey != nil)
}
