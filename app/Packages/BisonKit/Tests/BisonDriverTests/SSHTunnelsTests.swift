import BisonDomain
import Darwin
import Foundation
import MongoCore
import SuiteCore
import SuiteSSH
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonDriver

private func hostKey(_ fill: UInt8) -> SSHHostKey {
    SSHHostKey(blob: Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + Array(repeating: fill, count: 32)))
}

private let serverKey = hostKey(7)
private let otherKey = hostKey(9)
private let target = SSHForwarding.Target(host: "db.internal", port: 27017)

private func settings(
    host: String = "bastion.example.com", username: String = "deploy",
    authentication: SSHSettings.Authentication = .password, keyFilePath: String? = nil, configFilePath: String? = nil,
    trusted: SSHHostKeyRecord? = nil, port: Int? = nil
) -> SSHSettings {
    SSHSettings(
        host: host, port: port, username: username, authentication: authentication, keyFilePath: keyFilePath,
        configFilePath: configFilePath, trustedHostKey: trusted)
}

private func record(_ key: SSHHostKey, host: String = "bastion.example.com", port: Int = 22) -> SSHHostKeyRecord {
    SSHHostKeyRecord(host: host, port: port, algorithm: key.algorithm, fingerprint: key.fingerprint)
}

/// Every step reported, in order, and the last status of each.
private final class StepLog: Sendable {
    private let steps = Mutex<[ConnectionTestStep]>([])

    func append(_ step: ConnectionTestStep) { steps.withLock { $0.append(step) } }

    var all: [ConnectionTestStep] { steps.withLock { $0 } }

    func last(_ kind: ConnectionTestStep.Kind) -> ConnectionTestStep.Status? {
        all.last { $0.kind == kind }?.status
    }

    /// Steps last reported as running: Test Connection would show them spinning for good.
    var stillRunning: [ConnectionTestStep.Kind] {
        ConnectionTestStep.Kind.allCases.filter { last($0) == .running }
    }
}

/// The user's answers to host-key questions, and what was asked.
private final class TrustLog: Sendable {
    private let asked = Mutex<[SSHHostKeyRecord]>([])
    let answer: Bool

    init(answer: Bool = true) { self.answer = answer }

    var questions: [SSHHostKeyRecord] { asked.withLock { $0 } }

    func decide(_ key: SSHHostKeyRecord) async -> Bool {
        asked.withLock { $0.append(key) }
        return answer
    }
}

private func open(
    _ settings: SSHSettings, transports: FakeTransports, trust: TrustLog = TrustLog(), steps: StepLog = StepLog(),
    secret: String? = "pw", clock: TestClock = TestClock(), retryDelays: [Duration] = [.seconds(1)]
) async throws -> any SSHTunnelSession {
    let tunnels = LiveSSHTunnels(
        makeTransport: transports.make, clock: clock, retryDelays: retryDelays, homeDirectory: "/Users/me")
    let request = SSHTunnelRequest(settings: settings, secret: secret, target: target, trust: trust.decide)
    return try await tunnels.open(request, report: steps.append)
}

private func openError(
    _ settings: SSHSettings, transports: FakeTransports, trust: TrustLog = TrustLog(), steps: StepLog = StepLog()
) async -> Problem? {
    do {
        let session = try await open(settings, transports: transports, trust: trust, steps: steps)
        await session.stop()
        return nil
    } catch {
        return error as? Problem
    }
}

private func isListening(_ port: Int) -> Bool {
    let fd = LocalSockets.connect(port: port, timeoutSeconds: 1)
    defer { if fd >= 0 { close(fd) } }
    return fd >= 0
}

// MARK: Opening

@Test(
    "opening reports the server, the host key, signing in and forwarding", .spec("CONN-16", "CONN-05"),
    .timeLimit(.minutes(3)))
func tunnelOpensWithSteps() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey)])
    let trust = TrustLog()
    let steps = StepLog()
    let session = try await open(settings(), transports: transports, trust: trust, steps: steps)
    let made = try #require(transports.made.first)
    let listener = try #require(made.configuration.listener)
    #expect(session.localPort == listener.port && isListening(session.localPort))
    #expect(session.hostKey == record(serverKey))
    #expect(trust.questions == [record(serverKey)])  // never trusted before: asked, with type and fingerprint
    #expect(made.configuration.host == "bastion.example.com" && made.configuration.port == 22)
    #expect(made.configuration.username == "deploy" && made.configuration.authentication == .password("pw"))
    #expect(made.configuration.targetHost == "db.internal" && made.configuration.targetPort == 27017)
    // Only Bison may use the port: another app, or another user, can't ride the session to the database.
    #expect(made.configuration.allowedClients == .thisProcess)

    #expect(steps.last(.sshServer) == .passed("bastion.example.com:22"))
    #expect(steps.last(.sshHostKey) == .passed("ED25519 \(serverKey.fingerprint), trusted just now"))
    #expect(steps.last(.sshSignIn) == .passed("Signed in as deploy"))
    #expect(steps.last(.sshTunnel) == .passed("127.0.0.1:\(session.localPort) → db.internal:27017"))
    #expect(steps.all.first == ConnectionTestStep(.sshServer, .running))
    #expect(!steps.all.contains { $0.kind == .connect })  // MongoDB's own steps come from the connector

    await session.stop()
    #expect(!isListening(session.localPort))
    #expect(made.state == .closed)
}

@Test(
    "a key trusted for this server isn't asked about again; another server's key is", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func trustedKeysAreRemembered() async throws {
    let trust = TrustLog()
    let steps = StepLog()
    let known = try await open(
        settings(trusted: record(serverKey)), transports: FakeTransports([.ready(hostKey: serverKey)]), trust: trust,
        steps: steps)
    await known.stop()
    #expect(trust.questions.isEmpty)
    #expect(steps.last(.sshHostKey) == .passed("ED25519 \(serverKey.fingerprint), the key trusted before"))

    // The key was trusted for another server (or port): this one is new and asked about.
    let moved = try await open(
        settings(trusted: record(serverKey, host: "old.example.com")),
        transports: FakeTransports([.ready(hostKey: serverKey)]), trust: trust)
    await moved.stop()
    let otherPort = try await open(
        settings(trusted: record(serverKey, port: 2222)), transports: FakeTransports([.ready(hostKey: serverKey)]),
        trust: trust)
    await otherPort.stop()
    #expect(trust.questions == [record(serverKey), record(serverKey)])
}

@Test("a changed host key fails closed, with how to replace it deliberately", .spec("CONN-16"), .timeLimit(.minutes(3)))
func changedHostKeyFailsClosed() async throws {
    let transports = FakeTransports([.ready(hostKey: otherKey)])
    let trust = TrustLog()
    let steps = StepLog()
    let problem = try #require(
        await openError(settings(trusted: record(serverKey)), transports: transports, trust: trust, steps: steps))
    #expect(problem.title == "SSH host key has changed")
    #expect(problem.recoverySuggestion?.contains("Edit Connection ▸ SSH") == true)
    #expect(problem.details?.contains(otherKey.fingerprint) == true)
    #expect(trust.questions.isEmpty)  // never a question: it just fails
    // The server answered and showed its key: that step passed, even though no one was asked about the key.
    #expect(steps.last(.sshServer) == .passed("bastion.example.com:22"))
    #expect(steps.last(.sshHostKey) == .failed(problem))
    #expect(steps.last(.sshSignIn) == .skipped("Not reached") && steps.last(.server) == .skipped("Not reached"))
    #expect(steps.stillRunning.isEmpty)
    #expect(transports.made.first?.state.isTerminal == true)
    let port = try #require(transports.made.first?.configuration.listener?.port)
    #expect(!isListening(port))  // the port isn't kept for a tunnel that never opened
}

@Test("declining an unknown key stops before signing in", .spec("CONN-16"), .timeLimit(.minutes(3)))
func declinedHostKey() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey)])
    let steps = StepLog()
    let problem = try #require(
        await openError(settings(), transports: transports, trust: TrustLog(answer: false), steps: steps))
    #expect(problem.title == "SSH host key not trusted")
    #expect(steps.last(.sshServer) == .passed("bastion.example.com:22"))
    #expect(steps.last(.sshSignIn) == .skipped("Not reached"))
    #expect(steps.stillRunning.isEmpty)
    guard case .failed(.hostKeyRejected) = transports.made.first?.state else {
        Issue.record("expected a rejected key, got \(String(describing: transports.made.first?.state))")
        return
    }
}

@Test(
    "sign-in and connection failures are reported at their own step", .spec("CONN-16", "CONN-05"),
    .timeLimit(.minutes(3)))
func failuresAtTheirStep() async throws {
    let signIn = StepLog()
    let rejected = try #require(
        await openError(
            settings(),
            transports: FakeTransports([
                .failSigningIn(.authenticationFailed(username: "deploy"), hostKey: serverKey)
            ]), steps: signIn))
    #expect(rejected.title == "SSH sign-in as deploy failed")
    #expect(signIn.last(.sshHostKey) == .passed("ED25519 \(serverKey.fingerprint), trusted just now"))
    #expect(signIn.last(.sshSignIn) == .failed(rejected))
    #expect(signIn.last(.sshTunnel) == .skipped("Not reached"))
    #expect(signIn.stillRunning.isEmpty)

    let unreachable = StepLog()
    let refused = try #require(
        await openError(
            settings(),
            transports: FakeTransports([.failConnecting(.connectionRefused(host: "bastion.example.com", port: 22))]),
            steps: unreachable))
    #expect(refused.title == "SSH connection to bastion.example.com refused")
    #expect(unreachable.last(.sshServer) == .failed(refused))
    #expect(unreachable.last(.sshHostKey) == .skipped("Not reached"))
    #expect(unreachable.stillRunning.isEmpty)
}

@Test(
    "a tunnel that signed in but can't forward reports sign-in as passed and the tunnel step as failed",
    .spec("CONN-16", "CONN-05"), .timeLimit(.minutes(3)))
func failureAfterSigningIn() async throws {
    let steps = StepLog()
    let failure = SSHError.localListenerFailed(port: 0, errno: EBADF)
    let problem = try #require(
        await openError(
            settings(), transports: FakeTransports([.failSigningIn(failure, hostKey: serverKey)]), steps: steps))
    #expect(steps.last(.sshServer) == .passed("bastion.example.com:22"))
    #expect(steps.last(.sshHostKey) == .passed("ED25519 \(serverKey.fingerprint), trusted just now"))
    #expect(steps.last(.sshSignIn) == .passed("Signed in as deploy"))
    #expect(steps.last(.sshTunnel) == .failed(problem))
    #expect(steps.last(.connect) == .skipped("Not reached"))
    #expect(steps.stillRunning.isEmpty)
}

@Test("incomplete settings are explained before anything connects", .spec("CONN-16"), .timeLimit(.minutes(3)))
func incompleteSettings() async throws {
    let transports = FakeTransports([])
    let steps = StepLog()
    let noHost = try #require(await openError(settings(host: " "), transports: transports, steps: steps))
    #expect(noHost.title == "The SSH settings are incomplete" && noHost.message == "Enter the SSH server's host name.")
    #expect(steps.last(.sshServer) == .failed(noHost) && steps.last(.sshHostKey) == .skipped("Not reached"))
    #expect(steps.stillRunning.isEmpty)
    let noUser = try #require(await openError(settings(username: ""), transports: transports))
    #expect(noUser.message == "Enter the SSH user name.")
    let noKey = try #require(await openError(settings(authentication: .privateKey), transports: transports))
    #expect(noKey.message == "Choose the private key file.")
    #expect(transports.made.isEmpty)
}

@Test("key authentication uses the chosen key file and its passphrase", .spec("CONN-16"), .timeLimit(.minutes(3)))
func keyAuthentication() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey), .ready(hostKey: serverKey)])
    let withPassphrase = try await open(
        settings(authentication: .privateKey, keyFilePath: "/Users/me/.ssh/id_work"), transports: transports,
        secret: "phrase")
    await withPassphrase.stop()
    let without = try await open(
        settings(authentication: .privateKey, keyFilePath: "/Users/me/.ssh/id_work"), transports: transports, secret: ""
    )
    await without.stop()
    let key = SSHPrivateKey.file(URL(fileURLWithPath: "/Users/me/.ssh/id_work"))
    #expect(
        transports.made.map(\.configuration.authentication) == [
            .privateKey(key, passphrase: "phrase"), .privateKey(key, passphrase: nil),
        ])
}

@Test(
    "a config file's alias fills in the host, user and port; jump hosts are refused", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func configFileAliases() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bison-ssh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appendingPathComponent("config")
    try """
    Host work
      HostName real.example.com
      User ops
      Port 2200
    Host inner
      HostName 10.0.0.9
      ProxyJump work
    """.write(to: config, atomically: true, encoding: .utf8)

    let transports = FakeTransports([.ready(hostKey: serverKey), .ready(hostKey: serverKey)])
    let trust = TrustLog()
    let viaAlias = try await open(
        settings(host: "work", username: "", configFilePath: config.path), transports: transports, trust: trust)
    await viaAlias.stop()
    // What the form says wins over the config file, as on ssh's command line.
    let overridden = try await open(
        settings(host: "work", username: "me", configFilePath: config.path, port: 2222), transports: transports)
    await overridden.stop()
    let made = transports.made.map { ($0.configuration.host, $0.configuration.port, $0.configuration.username) }
    #expect(made.map(\.0) == ["real.example.com", "real.example.com"])
    #expect(made.map(\.1) == [2200, 2222] && made.map(\.2) == ["ops", "me"])
    #expect(trust.questions == [record(serverKey, host: "real.example.com", port: 2200)])

    let proxied = try #require(
        await openError(settings(host: "inner", configFilePath: config.path), transports: transports))
    #expect(proxied.title == "“inner” is reached through another server")
    #expect(proxied.message.contains("ProxyJump"))
    let missing = try #require(
        await openError(settings(configFilePath: folder.appendingPathComponent("nope").path), transports: transports))
    #expect(missing.title == "Tallhorn can't read the SSH config file “nope”")
    #expect(transports.made.count == 2)
}

// MARK: Restarts

@Test(
    "a dropped tunnel restarts on the same port after a backoff, accepting only the key trusted", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func droppedTunnelRestarts() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey), .ready(hostKey: serverKey)])
    let clock = TestClock()
    let trust = TrustLog()
    let session = try await open(
        settings(), transports: transports, trust: trust, clock: clock, retryDelays: [.seconds(1), .seconds(5)])
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)

    transports.made[0].drop(.connectionLost(detail: "the SSH server closed the connection"))
    let lost = SSHError.connectionLost(detail: "the SSH server closed the connection").problem
    #expect(await statuses.next() == .reconnecting(attempt: 1, problem: lost))
    await clock.waitForSleepers()
    #expect(transports.made.count == 1)  // the backoff comes first
    #expect(isListening(session.localPort))  // and the port stays taken meanwhile
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .up)

    let replacement = try #require(transports.made.last)
    #expect(transports.made.count == 2)
    #expect(replacement.configuration.listener === transports.made[0].configuration.listener)
    #expect(replacement.configuration.hostKeyPolicy == .requireFingerprint(serverKey.fingerprint))
    #expect(trust.questions.count == 1)  // asked once, when it first opened
    await session.stop()
    #expect(await statuses.next() == nil)
    #expect(!isListening(session.localPort))
}

@Test("restarts back off longer each time, then give up", .spec("CONN-16"), .timeLimit(.minutes(3)))
func restartsGiveUp() async throws {
    let refused = SSHError.connectionRefused(host: "bastion.example.com", port: 22)
    let transports = FakeTransports([.ready(hostKey: serverKey), .failConnecting(refused), .failConnecting(refused)])
    let clock = TestClock()
    let session = try await open(
        settings(), transports: transports, clock: clock, retryDelays: [.seconds(1), .seconds(2)])
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    transports.made[0].drop(.timedOut(host: "bastion.example.com"))
    #expect(
        await statuses.next()
            == .reconnecting(attempt: 1, problem: SSHError.timedOut(host: "bastion.example.com").problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .reconnecting(attempt: 2, problem: refused.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    #expect(clock.pendingSleepCount == 1 && transports.made.count == 2)  // the second wait is longer
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .failed(refused.problem))
    #expect(await statuses.next() == nil)
    #expect(transports.made.count == 3)
    // Gave up, but the port stays taken until the caller has closed what used it and stops the tunnel.
    #expect(isListening(session.localPort))
    await session.stop()
    #expect(!isListening(session.localPort))
}

@Test(
    "after a drop, a different host key fails closed without more attempts", .spec("CONN-16"), .timeLimit(.minutes(3)))
func restartWithChangedKeyFailsClosed() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey), .ready(hostKey: otherKey)])
    let clock = TestClock()
    let trust = TrustLog()
    let session = try await open(
        settings(), transports: transports, trust: trust, clock: clock, retryDelays: [.seconds(1), .seconds(1)])
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    transports.made[0].drop(.connectionLost(detail: "reset"))
    _ = await statuses.next()
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    guard case .failed(let problem) = await statuses.next() else {
        Issue.record("expected the tunnel to give up")
        return
    }
    #expect(problem.title == "SSH host key has changed")
    #expect(trust.questions.count == 1 && transports.made.count == 2 && clock.pendingSleepCount == 0)
    await session.stop()
}

@Test("credentials refused after a drop aren't retried", .spec("CONN-16"), .timeLimit(.minutes(3)))
func nonRetryableDrop() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey)])
    let clock = TestClock()
    let session = try await open(settings(), transports: transports, clock: clock)
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    let refused = SSHError.authenticationFailed(username: "deploy")
    transports.made[0].drop(refused)
    #expect(await statuses.next() == .failed(LiveSSHTunnels.problem(for: refused)))
    #expect(clock.pendingSleepCount == 0 && transports.made.count == 1)
    // Late subscribers see where it ended.
    var late = session.statusUpdates().makeAsyncIterator()
    #expect(await late.next() == .failed(LiveSSHTunnels.problem(for: refused)))
    #expect(await late.next() == nil)
    await session.stop()
}

@Test("stopping during the backoff stops for good and frees the port", .spec("CONN-16"), .timeLimit(.minutes(3)))
func stopDuringBackoff() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey), .ready(hostKey: serverKey)])
    let clock = TestClock()
    let session = try await open(settings(), transports: transports, clock: clock)
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    transports.made[0].drop(.connectionLost(detail: "reset"))
    _ = await statuses.next()
    await clock.waitForSleepers()
    await session.stop()
    #expect(await statuses.next() == nil)
    clock.advance(by: .seconds(5))
    #expect(transports.made.count == 1)
    #expect(!isListening(session.localPort))
    var afterwards = session.statusUpdates().makeAsyncIterator()
    #expect(await afterwards.next() != nil)
    #expect(await afterwards.next() == nil)  // a stopped tunnel's updates end at once
    await session.stop()  // twice is harmless
}

@Test("stopping while a restart is connecting stops that attempt too", .spec("CONN-16"), .timeLimit(.minutes(3)))
func stopDuringRestart() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey), .hang])
    let clock = TestClock()
    let session = try await open(settings(), transports: transports, clock: clock)
    transports.made[0].drop(.connectionLost(detail: "reset"))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    await transports.waitForTransports(2)
    await transports.made[1].waitUntil(.connecting)
    await session.stop()
    #expect(transports.made[1].state == .closed)
    #expect(!isListening(session.localPort))
}

@Test(
    "a tunnel that keeps dropping right after each restart gives up once the delays run out", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func shortLivedRestartsCountTowardTheLimit() async throws {
    // A MongoDB host behind the bastion that stops answering makes SSH give up on the whole session, again and again.
    let lost = SSHError.connectionLost(detail: "The server didn't answer a forwarding request in time.")
    let transports = FakeTransports(Array(repeating: .ready(hostKey: serverKey), count: 3))
    let clock = TestClock()
    let session = try await open(
        settings(), transports: transports, clock: clock, retryDelays: [.seconds(1), .seconds(2)])
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    clock.advance(by: .seconds(1))
    transports.made[0].drop(lost)
    #expect(await statuses.next() == .reconnecting(attempt: 1, problem: lost.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .up)
    // Up for a second only: the next drop goes on with the schedule instead of starting it over.
    clock.advance(by: .seconds(1))
    transports.made[1].drop(lost)
    #expect(await statuses.next() == .reconnecting(attempt: 2, problem: lost.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    #expect(clock.pendingSleepCount == 1)  // the second delay is the longer one
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .up)
    clock.advance(by: .seconds(59))  // just short of a minute still counts as short-lived
    transports.made[2].drop(lost)
    #expect(await statuses.next() == .failed(lost.problem))
    #expect(await statuses.next() == nil)
    #expect(transports.made.count == 3 && clock.pendingSleepCount == 0)
    await session.stop()
}

@Test(
    "a tunnel that stayed up for a minute starts the delays over after its next drop", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func stableTunnelGetsFreshSchedule() async throws {
    let lost = SSHError.connectionLost(detail: "the SSH server closed the connection")
    let transports = FakeTransports(Array(repeating: .ready(hostKey: serverKey), count: 4))
    let clock = TestClock()
    let session = try await open(
        settings(), transports: transports, clock: clock, retryDelays: [.seconds(1), .seconds(2)])
    var statuses = session.statusUpdates().makeAsyncIterator()
    #expect(await statuses.next() == .up)
    transports.made[0].drop(lost)
    #expect(await statuses.next() == .reconnecting(attempt: 1, problem: lost.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))
    #expect(await statuses.next() == .up)
    clock.advance(by: .seconds(60))
    transports.made[1].drop(lost)
    #expect(await statuses.next() == .reconnecting(attempt: 1, problem: lost.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(1))  // the first, shortest delay again
    #expect(await statuses.next() == .up)
    // And the whole schedule is there again: a quick drop now is only the second attempt.
    transports.made[2].drop(lost)
    #expect(await statuses.next() == .reconnecting(attempt: 2, problem: lost.problem))
    await clock.waitForSleepers()
    clock.advance(by: .seconds(2))
    #expect(await statuses.next() == .up)
    #expect(transports.made.count == 4)
    await session.stop()
}

// MARK: Stopping

@Test(
    "stopping from a task that's already cancelled still waits for the transport before freeing the port",
    .spec("CONN-16"), .timeLimit(.minutes(3)))
func stopFromCancelledTaskWaits() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey)])
    let session = try await open(settings(), transports: transports)
    let transport = try #require(transports.made.first)
    transport.stopLate()
    // A connection attempt that's being abandoned stops its tunnel from its own, cancelled, task.
    let stopping = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        await session.stop()
    }
    await transport.waitUntilStopRequested()
    #expect(isListening(session.localPort))  // the transport is still stopping
    transport.finishStopping()
    await stopping.value
    #expect(transport.listenerOpenWhenStopped == true)
    #expect(!isListening(session.localPort))
}

@Test(
    "two stops at once both wait for the one transport stop, and only then is the port freed", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func concurrentStopsWaitForTheSameStop() async throws {
    let transports = FakeTransports([.ready(hostKey: serverKey)])
    let session = try await open(settings(), transports: transports)
    let transport = try #require(transports.made.first)
    transport.stopLate()
    let first = Task { await session.stop() }
    await transport.waitUntilStopRequested()
    let second = Task { await session.stop() }
    #expect(isListening(session.localPort))
    transport.finishStopping()
    await first.value
    await second.value
    #expect(transport.stopCalls == 1)
    #expect(transport.listenerOpenWhenStopped == true)
    #expect(!isListening(session.localPort))
    await session.stop()  // and a later one returns at once
    #expect(transport.stopCalls == 1)
}

@Test(
    "cancelling an open waits until its transport has stopped before freeing the port", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func cancelledOpenWaitsForTheTransport() async throws {
    let transports = FakeTransports([.hang])
    let steps = StepLog()
    let opening = Task { try await open(settings(), transports: transports, steps: steps) }
    await transports.waitForTransports(1)
    let transport = transports.made[0]
    transport.stopLate()
    await transport.waitUntil(.connecting)
    opening.cancel()
    await transport.waitUntilStopRequested()
    let port = try #require(transport.configuration.listener?.port)
    #expect(isListening(port))  // the engine may still be accepting on it
    transport.finishStopping()
    let result = await opening.result
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(transport.listenerOpenWhenStopped == true)
    #expect(!isListening(port))
}

@Test("which failures are worth another try", .spec("CONN-16"), .timeLimit(.minutes(3)))
func retryableFailures() {
    let key = serverKey
    let retried: [SSHError] = [
        .connectionLost(detail: ""), .timedOut(host: "h"), .hostUnreachable(host: "h"), .hostNotFound(host: "h"),
        .connectionRefused(host: "h", port: 22), .handshakeFailed(detail: ""), .unexpected(code: 1, detail: ""),
    ]
    let final: [SSHError] = [
        .hostKeyMismatch(expected: "x", actual: key), .hostKeyRejected(key), .authenticationFailed(username: "u"),
        .authenticationMethodUnavailable(offered: []), .privateKeyUnreadable(detail: ""),
        .localListenerFailed(port: 1, errno: EADDRINUSE), .cancelled,
    ]
    #expect(retried.allSatisfy(LiveSSHTunnels.isRetryable))
    #expect(!final.contains(where: LiveSSHTunnels.isRetryable))
    #expect(
        LiveSSHTunnels.problem(for: .privateKeyUnreadable(detail: "x")).recoverySuggestion
            == "Check the key file and its passphrase in Edit Connection ▸ SSH.")
    #expect(LiveSSHTunnels.problem(for: .timedOut(host: "h")) == SSHError.timedOut(host: "h").problem)
    #expect(
        LiveSSHTunnels.failedStep(for: .localListenerFailed(port: 1, errno: EADDRINUSE), signingIn: true) == .sshTunnel)
    #expect(LiveSSHTunnels.userHomeDirectory?.isEmpty == false)
}

// MARK: Connecting through a tunnel

@Test(
    "a connection with SSH never connects directly: only through its open tunnel", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func connectorUsesTheTunnel() throws {
    var profile = ConnectionProfile(
        name: "x", uri: "mongodb://ann:pw@db.internal:27017,b:1/?replicaSet=rs", ssh: SSHSettings(host: "bastion"))
    #expect(throws: Problem.self) { _ = try LiveDatabaseConnector.uriToOpen(profile) }
    profile.ssh?.forwardedPort = 40000
    #expect(try LiveDatabaseConnector.uriToOpen(profile) == "mongodb://ann:pw@127.0.0.1:40000/?directConnection=true")
    #expect(try LiveDatabaseConnector.uriToOpen(ConnectionProfile(name: "x", uri: "mongodb://h")) == "mongodb://h")
}

@Test(
    "without its tunnel an SSH connection fails at once, in connect and in Test Connection", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func connectorRefusesWithoutTunnel() async {
    let profile = ConnectionProfile(name: "x", uri: "mongodb://db.internal", ssh: SSHSettings(host: "bastion"))
    let error = await #expect(throws: Problem.self) { _ = try await LiveDatabaseConnector().connect(to: profile) }
    #expect(error?.title == "The SSH tunnel isn't open")
    var steps: [ConnectionTestStep] = []
    for await step in LiveDatabaseConnector().test(profile) { steps.append(step) }
    #expect(steps.first?.kind == .connect && steps.first?.isFailure == true)
    #expect(steps.dropFirst().allSatisfy { $0.status == .skipped("Not reached") })
}

@Test(
    "failing to reach MongoDB through a tunnel points at the SSH server's network, or at TLS", .spec("CONN-16"),
    .timeLimit(.minutes(3)))
func tunnelHints() throws {
    let tunneled = ConnectionProfile(
        name: "x", uri: "mongodb://db.internal/?tls=true", ssh: SSHSettings(host: "bastion", port: 2222))
    let base = Problem(title: "Can't reach db.internal", message: "No server responded in time.")
    let unreachable = MongoError(domain: .client, rawDomain: 0, code: 0, message: "No suitable servers found")
    #expect(
        LiveDatabaseConnector.throughTunnel(base, error: unreachable, profile: tunneled).recoverySuggestion
            == "Check that the SSH server can reach db.internal:27017, the host in the connection string, as it sees it."
    )
    let tls = MongoError(domain: .client, rawDomain: 0, code: 0, message: "TLS handshake failed: certificate verify")
    #expect(
        LiveDatabaseConnector.throughTunnel(base, error: tls, profile: tunneled).recoverySuggestion?.contains(
            "Allow invalid host names") == true)
    // Sign-in failures, server errors and direct connections keep their own advice.
    let auth = MongoError(domain: .server, rawDomain: 17, code: 18, message: "Authentication failed")
    #expect(LiveDatabaseConnector.throughTunnel(base, error: auth, profile: tunneled) == base)
    #expect(
        LiveDatabaseConnector.throughTunnel(
            base, error: unreachable, profile: ConnectionProfile(name: "x", uri: "mongodb://h")) == base)
    #expect(LiveDatabaseConnector.throughTunnel(base, error: CancellationError(), profile: tunneled) == base)
}
