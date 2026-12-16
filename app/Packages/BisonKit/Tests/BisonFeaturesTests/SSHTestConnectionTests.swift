import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

/// A connector whose Test Connection opens "pools" step by step, as the live one does, and closes each before it
/// returns. A step can be held the way libmongoc's server selection holds it: cancelling doesn't end it, only
/// `release()` does. With `reportsWhenCancelled`, it still reports a step after it was cancelled.
private nonisolated final class PoolTestConnector: DatabaseConnector {
    private struct State {
        var open = 0
        var opened = 0
        var holdAt: ConnectionTestStep.Kind?
        var gate: CheckedContinuation<Void, Never>?
        var released = false
        var waiters: [ResumeOnce] = []
        var reportsWhenCancelled = false
    }

    private let state = Mutex(State())

    /// Pools open right now.
    var openPools: Int { state.withLock { $0.open } }
    var openedPools: Int { state.withLock { $0.opened } }

    /// Holds the next test at `step` (`.connect` or `.authenticate`), with its pool open.
    func holdNextTest(at step: ConnectionTestStep.Kind, reportsWhenCancelled: Bool = false) {
        state.withLock { state in
            state.holdAt = step
            state.released = false
            state.reportsWhenCancelled = reportsWhenCancelled
        }
    }

    /// Waits until a test is held (or the waiting test is cancelled).
    func waitUntilHolding() async {
        let waiter = ResumeOnce()
        let held = state.withLock { state -> Bool in
            if state.gate != nil { return true }
            state.waiters.append(waiter)
            return false
        }
        if !held { await waiter.suspend() }
    }

    func release() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.gate = nil }
            return state.gate
        }
        gate?.resume()
    }

    func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        throw Problem(title: "Not used", message: "Only Test Connection runs here.")
    }

    func test(_ profile: ConnectionProfile, report: (ConnectionTestStep) -> Void) async {
        let (hold, reportsWhenCancelled) = state.withLock { state in
            defer { state.holdAt = nil }
            return (state.holdAt, state.reportsWhenCancelled)
        }
        report(ConnectionTestStep(.connect, .running))
        openPool()
        if hold == .connect { await waitForRelease() }
        closePool()
        if hold == .connect, reportsWhenCancelled {
            report(ConnectionTestStep(.connect, .failed(Problem(title: "Late", message: "From a cancelled test."))))
        }
        guard !Task.isCancelled else { return }
        report(ConnectionTestStep(.connect, .passed("Standalone server")))
        report(ConnectionTestStep(.authenticate, .running))
        openPool()
        if hold == .authenticate { await waitForRelease() }
        guard !Task.isCancelled else { return closePool() }
        report(ConnectionTestStep(.authenticate, .passed("Signed in")))
        report(ConnectionTestStep(.server, .passed("MongoDB 8.0")))
        closePool()
    }

    private func openPool() {
        state.withLock { state in
            state.open += 1
            state.opened += 1
        }
    }

    private func closePool() { state.withLock { $0.open -= 1 } }

    /// Holds until `release()`, whatever happens to the task meanwhile.
    private func waitForRelease() async {
        await withCheckedContinuation { gate in
            let (released, waiters) = state.withLock { state -> (Bool, [ResumeOnce]) in
                if state.released { return (true, []) }
                state.gate = gate
                defer { state.waiters.removeAll() }
                return (false, state.waiters)
            }
            for waiter in waiters { waiter.resume() }
            if released { gate.resume() }
        }
    }
}

private let bastionKey = FakeSSHTunnelOpener.key(host: "bastion.example.com", port: 22)

/// A workspace with the editor open on an SSH connection whose server key is trusted.
@MainActor
private func editorSetup(connector: PoolTestConnector = PoolTestConnector()) throws -> (
    WorkspaceModel, ConnectionEditorModel, FakeSSHTunnelOpener, FakeConnectionFileAccess
) {
    let tunnels = FakeSSHTunnelOpener()
    let files = FakeConnectionFileAccess()
    let model = WorkspaceModel(connector: connector, fileAccess: files, tunnels: tunnels)
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://app@db.internal"
    editor.usesSSH = true
    editor.ssh = SSHSettings(host: "bastion.example.com", username: "deploy", trustedHostKey: bastionKey)
    return (model, editor, tunnels, files)
}

/// The pools still open when a tunnel stopped, once it has.
private nonisolated final class PoolsAtStop: Sendable {
    private let value = Mutex<Int?>(nil)

    /// Nil until the tunnel stopped.
    var count: Int? { value.withLock { $0 } }
    func record(_ count: Int) { value.withLock { $0 = count } }
}

private func poolsOpenWhenStopped(_ session: FakeSSHTunnelSession, _ connector: PoolTestConnector) -> PoolsAtStop {
    let open = PoolsAtStop()
    session.whenStopped { open.record(connector.openPools) }
    return open
}

// MARK: Teardown order (SA2)

@Test(
    "a test that completes closes its pools before the tunnel stops, then releases the files",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func completedTestClosesPoolsFirst() async throws {
    let connector = PoolTestConnector()
    let (model, editor, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .authenticate)  // only to watch the tunnel stop: the test goes on to the end
    let test = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let session = try #require(tunnels.sessions.first)
    let atStop = poolsOpenWhenStopped(session, connector)
    connector.release()
    await test.value
    #expect(session.isStopped && atStop.count == 0 && connector.openedPools == 2)
    #expect(files.calls.held == 0 && editor.testSucceeded == true)
}

@Test(
    "cancelling while the Connect step's pool is open stops the tunnel only once that pool is closed",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func cancelDuringConnect() async throws {
    let connector = PoolTestConnector()
    let (model, editor, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .connect)
    let test = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let session = try #require(tunnels.sessions.first)
    let atStop = poolsOpenWhenStopped(session, connector)
    editor.cancelTest()
    // Nothing spins on: the step that was running wasn't reached.
    #expect(!editor.testSteps.contains { $0.status == .running } && !editor.isTesting)
    #expect(editor.testSteps.first { $0.kind == .connect }?.status == .skipped("Not reached"))
    // Its pool can't be interrupted: the tunnel keeps its port until it's closed.
    #expect(!session.isStopped && connector.openPools == 1 && files.calls.held == 1)
    connector.release()
    await test.value
    #expect(session.isStopped && atStop.count == 0)
    #expect(connector.openedPools == 1)  // a cancelled test opens no pool after
    #expect(files.calls.held == 0)
}

@Test(
    "cancelling while authenticating stops the tunnel only once the authenticated pool is closed",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func cancelDuringAuthenticate() async throws {
    let connector = PoolTestConnector()
    let (model, editor, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .authenticate)
    let test = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let session = try #require(tunnels.sessions.first)
    let atStop = poolsOpenWhenStopped(session, connector)
    editor.cancelTest()
    #expect(!session.isStopped && connector.openPools == 1)
    connector.release()
    await test.value
    #expect(session.isStopped && atStop.count == 0 && files.calls.held == 0)
    #expect(editor.testSteps.first { $0.kind == .authenticate }?.status == .skipped("Not reached"))
}

@Test(
    "pressing Test again: each test's tunnel stops after its own pools, and the old test's steps stay out",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func testPressedAgain() async throws {
    let connector = PoolTestConnector()
    let (model, editor, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .connect, reportsWhenCancelled: true)
    let first = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let firstSession = try #require(tunnels.sessions.first)
    let firstAtStop = poolsOpenWhenStopped(firstSession, connector)

    await model.testEditorConnection()
    let secondSession = try #require(tunnels.sessions.last)
    #expect(secondSession !== firstSession && secondSession.isStopped)
    #expect(!firstSession.isStopped && connector.openPools == 1)  // the first test's pool is still open
    let secondSteps = editor.testSteps
    #expect(editor.testSucceeded == true)

    connector.release()
    await first.value
    #expect(firstSession.isStopped && firstAtStop.count == 0 && files.calls.held == 0)
    // The superseded test reported once it was let go: none of it shows in the newer test's list.
    #expect(editor.testSteps == secondSteps)
}

@Test(
    "Save during a test closes the editor; the tunnel still waits for the test's pool",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func saveDuringATest() async throws {
    let connector = PoolTestConnector()
    let (model, _, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .connect)
    let test = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let session = try #require(tunnels.sessions.first)
    let atStop = poolsOpenWhenStopped(session, connector)
    #expect(await model.commitEditor())
    #expect(model.editor == nil && !session.isStopped)
    connector.release()
    await test.value
    #expect(session.isStopped && atStop.count == 0 && files.calls.held == 0)
}

@Test(
    "closing the editor during a test: the tunnel still waits for the test's pool", .spec("CONN-16", "CONN-05"),
    .timeLimit(.minutes(3)))
func editorClosedDuringATest() async throws {
    let connector = PoolTestConnector()
    let (model, _, tunnels, files) = try editorSetup(connector: connector)
    connector.holdNextTest(at: .connect)
    let test = Task { await model.testEditorConnection() }
    await connector.waitUntilHolding()
    let session = try #require(tunnels.sessions.first)
    let atStop = poolsOpenWhenStopped(session, connector)
    model.cancelEditor()
    #expect(!session.isStopped)
    connector.release()
    await test.value
    #expect(session.isStopped && atStop.count == 0 && files.calls.held == 0)
}

// MARK: Steps (SA7)

@Test(
    "steps a superseded test's tunnel reports late don't land in the newer test's list", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func supersededTunnelSteps() async throws {
    let (model, editor, _, files) = try editorSetup()
    editor.forgetHostKey()  // asked about: the first test waits on the question
    let surface = HostKeyPrompt.Surface.sheet(editor.id)
    let first = Task { await model.testEditorConnection() }
    try await waitUntil { model.hostKeyPrompt(on: surface) != nil }
    let firstPrompt = try #require(model.hostKeyPrompt(on: surface))

    let second = Task { await model.testEditorConnection() }
    // The first question is withdrawn with its test; the second test asks again.
    try await waitUntil { model.hostKeyPrompt(on: surface).map { $0.id != firstPrompt.id } ?? false }
    await first.value  // its tunnel failed, and its relay reported "not trusted" after the second test began
    #expect(editor.testSteps.first { $0.kind == .sshHostKey }?.status == .running)
    #expect(!editor.testSteps.contains { $0.isFailure })

    model.answerHostKey(try #require(model.hostKeyPrompt(on: surface)).id, trust: true)
    await second.value
    #expect(editor.testSucceeded == true && files.calls.held == 0)
    // Trusting the key during the test isn't a change to what was tested (QA review R6).
    #expect(editor.ssh.trustedHostKey != nil && !editor.testResultsAreOutdated)
    editor.ssh.host = "other.example.com"
    #expect(editor.testResultsAreOutdated)
}

// MARK: Never silent (SA4)

@Test(
    "where SSH tunnels aren't available, Test Connection fails at SSH Server and says why", .spec("CONN-16", "CONN-05"),
    .timeLimit(.minutes(3)))
func testWithoutTunnels() async throws {
    let model = WorkspaceModel(connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess())
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://db.internal"
    editor.usesSSH = true
    editor.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
    await model.testEditorConnection()
    #expect(editor.testSteps.map(\.kind) == ConnectionTestStep.Kind.allCases)
    guard case .failed(let problem)? = editor.testSteps.first?.status else {
        Issue.record("expected SSH Server to fail: \(editor.testSteps)")
        return
    }
    #expect(problem.title == "SSH tunnels aren't available here")
    #expect(editor.testSteps.dropFirst().allSatisfy { $0.status == .skipped("Not reached") })
    #expect(editor.testSucceeded == false)
}

/// An opener that fails without reporting where.
private struct SilentlyFailingTunnels: SSHTunnelOpener {
    func open(_ request: SSHTunnelRequest, report: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> any SSHTunnelSession
    {
        throw FakeError()
    }
}

@Test(
    "a tunnel that fails without saying where still ends Test Connection with a failed step", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func silentTunnelFailure() async throws {
    let model = WorkspaceModel(
        connector: ScriptedDatabaseConnector(), fileAccess: FakeConnectionFileAccess(),
        tunnels: SilentlyFailingTunnels())
    model.beginNewConnection()
    let editor = try #require(model.editor)
    editor.uriText = "mongodb://db.internal"
    editor.usesSSH = true
    editor.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
    await model.testEditorConnection()
    #expect(editor.testSteps.first?.kind == .sshServer && editor.testSteps.first?.isFailure == true)
    #expect(editor.testSteps.count == ConnectionTestStep.Kind.allCases.count && editor.testSucceeded == false)
}

@Test(
    "an SSH key file that can't be opened fails Test Connection at SSH Server", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func testWithMissingKeyFile() async throws {
    let (model, editor, tunnels, files) = try editorSetup()
    let missing = Problem(title: "Can't find the SSH key file “k”", message: "It was moved or deleted.")
    files.failOpening(with: SSHTunnelFailure(missing))
    await model.testEditorConnection()
    #expect(editor.testSteps.first == ConnectionTestStep(.sshServer, .failed(missing)))
    #expect(editor.testSteps.dropFirst().allSatisfy { $0.status == .skipped("Not reached") })
    #expect(tunnels.requests.isEmpty && files.calls.held == 0)
}

@Test(
    "a trusted key that can't be read fails Test Connection at the host key, without a question", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func testWithUnreadableTrustedKey() async throws {
    let (model, editor, tunnels, files) = try editorSetup()
    editor.ssh.trustedHostKey = nil
    editor.ssh.hasUnreadableTrustedHostKey = true
    await model.testEditorConnection()
    guard case .failed(let problem)? = editor.testSteps.first(where: { $0.kind == .sshHostKey })?.status else {
        Issue.record("expected the host key step to fail: \(editor.testSteps)")
        return
    }
    #expect(problem.title == "Tallhorn can't read the trusted SSH host key")
    #expect(model.hostKeyPrompts.isEmpty && tunnels.sessions.isEmpty && files.calls.held == 0)
}

@Test(
    "a connector without step detail closes what it opened before its test returns", .spec("CONN-05"),
    .timeLimit(.minutes(3)))
func defaultTestClosesItsClient() async {
    let connector = ScriptedDatabaseConnector()
    var steps: [ConnectionTestStep] = []
    await connector.test(ConnectionProfile(name: "x", uri: "mongodb://h")) { steps.append($0) }
    #expect(steps.map(\.kind) == [.connect, .connect] && steps.last?.isFailure == false)
    #expect(connector.calls.close == 1)
    // A list that fails still closes the client.
    connector.failListDatabases(with: FakeError())
    await connector.test(ConnectionProfile(name: "x", uri: "mongodb://h")) { steps.append($0) }
    #expect(steps.last?.isFailure == true && connector.calls.close == 2)
}
