import BisonDomain
import Foundation
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonDriver

/// Host keys a test's "user" was asked about.
private final class Questions: Sendable {
    private let asked = Mutex<[SSHHostKeyRecord]>([])
    var all: [SSHHostKeyRecord] { asked.withLock { $0 } }

    func trust(_ key: SSHHostKeyRecord) async -> Bool {
        asked.withLock { $0.append(key) }
        return true
    }
}

/// The steps a tunnel reported, in order.
private final class Steps: Sendable {
    private let reported = Mutex<[ConnectionTestStep]>([])

    func append(_ step: ConnectionTestStep) { reported.withLock { $0.append(step) } }

    func last(_ kind: ConnectionTestStep.Kind) -> ConnectionTestStep.Status? {
        reported.withLock { steps in steps.last { $0.kind == kind }?.status }
    }
}

// Real MongoDB through a real libssh2 tunnel to the local unprivileged sshd (see TestSSHD). Serialized: starting sshd
// blocks, and the tunnel restart below kills sshd's sessions. Two minutes, not one: the first test to need MongoDB
// starts the shared mongod.
@Suite(
    .tags(.integration, .ssh), .integrationOnly, .sshdAvailable, .serialized, .timeLimit(.minutes(2)),
    .spec("CONN-16"))
struct SSHTunnelIntegrationTests {
    private func settings(_ sshd: TestSSHD, trusted: SSHHostKeyRecord? = nil) -> SSHSettings {
        SSHSettings(
            host: "127.0.0.1", port: sshd.port, username: NSUserName(), authentication: .privateKey,
            keyFilePath: sshd.keys.ed25519.path, trustedHostKey: trusted)
    }

    @Test("MongoDB through a tunnel: browse, test, survive a dropped SSH connection and stop", .spec("CONN-05"))
    func browseThroughTunnel() async throws {
        let cluster = try await TestCluster.shared()
        let sshd = try await TestSSHD.start()
        var profile = ConnectionProfile(name: "Through SSH", uri: cluster.uri, ssh: settings(sshd))
        let questions = Questions()
        let tunnels = LiveSSHTunnels(retryDelays: [.milliseconds(100), .milliseconds(250), .seconds(1), .seconds(2)])
        let session = try await tunnels.open(
            SSHTunnelRequest(
                settings: try #require(profile.ssh), secret: nil, target: try SSHForwarding.target(of: profile.uri),
                trust: questions.trust),
            report: { _ in })
        // Asked once, about the server's real key, before signing in.
        #expect(questions.all.map(\.fingerprint) == [sshd.keys.hostFingerprint])
        #expect(session.hostKey == questions.all.first)

        profile.ssh?.forwardedPort = session.localPort
        let connector = LiveDatabaseConnector(serverSelectionTimeoutMS: 5_000)
        let client = try await connector.connect(to: profile)
        #expect(try await !client.listDatabases().isEmpty)

        var steps: [ConnectionTestStep] = []
        for await step in connector.test(profile) where step.status != .running { steps.append(step) }
        #expect(steps.first { $0.kind == .connect }.map { !$0.isFailure } == true)
        #expect(steps.first { $0.kind == .server }.map { !$0.isFailure } == true)

        // The SSH connection drops: the tunnel comes back on the same port and the pool reconnects through it.
        var statuses = session.statusUpdates().makeAsyncIterator()
        #expect(await statuses.next() == .up)
        sshd.killSessions()
        guard case .reconnecting(attempt: 1, _) = await statuses.next() else {
            Issue.record("expected the tunnel to restart")
            return
        }
        #expect(await statuses.next() == .up)
        #expect(try await !client.listDatabases().isEmpty)
        #expect(questions.all.count == 1)  // a restart never asks again

        await client.close()
        await session.stop()
        #expect(LocalSockets.connect(port: session.localPort, timeoutSeconds: 1) < 0)
    }

    @Test("a server whose key isn't the trusted one is refused before signing in", .spec("CONN-05"))
    func changedKeyRefused() async throws {
        let sshd = try await TestSSHD.start()
        let stale = SSHHostKeyRecord(
            host: "127.0.0.1", port: sshd.port, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let questions = Questions()
        let steps = Steps()
        let error = await #expect(throws: Problem.self) {
            _ = try await LiveSSHTunnels().open(
                SSHTunnelRequest(
                    settings: settings(sshd, trusted: stale), secret: nil,
                    target: SSHForwarding.Target(host: "127.0.0.1", port: 1), trust: questions.trust),
                report: steps.append)
        }
        #expect(error?.title == "SSH host key has changed")
        #expect(error?.details?.contains(sshd.keys.hostFingerprint) == true)
        #expect(questions.all.isEmpty)
        // Test Connection: the server answered, its key didn't match, and nothing is left running.
        #expect(steps.last(.sshServer) == .passed("127.0.0.1:\(sshd.port)"))
        #expect(steps.last(.sshHostKey).map { if case .failed = $0 { true } else { false } } == true)
        #expect(steps.last(.sshSignIn) == .skipped("Not reached"))
        #expect(!ConnectionTestStep.Kind.allCases.contains { steps.last($0) == .running })
    }
}
