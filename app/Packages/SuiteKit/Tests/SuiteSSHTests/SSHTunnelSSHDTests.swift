import Darwin
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import SuiteSSH

// Functional tests against a real, unprivileged OpenSSH `sshd` on loopback (see TestSSHD). Password checks always
// fail there (no access to password hashes), and failing logins use a user name that doesn't exist so no real
// account ever sees a failed attempt.

private let invalidUser = "suite-ssh-no-such-user"

private func tunnelConfiguration(
    _ sshd: TestSSHD, user: String = NSUserName(), authentication: SSHAuthentication? = nil,
    policy: SSHHostKeyPolicy = .trustOnFirstUse, targetPort: Int, keepAlive: Duration? = .seconds(15)
) throws -> SSHTunnelConfiguration {
    let key = try Data(contentsOf: sshd.keys.ed25519)
    return SSHTunnelConfiguration(
        host: "127.0.0.1", port: sshd.port, username: user,
        authentication: authentication ?? .privateKey(.contents(key), passphrase: nil), hostKeyPolicy: policy,
        targetHost: "127.0.0.1", targetPort: targetPort, connectTimeout: .seconds(10), keepAliveInterval: keepAlive)
}

private func startError(_ configuration: SSHTunnelConfiguration) async -> SSHError? {
    let tunnel = SSHTunnel(configuration: configuration)
    do {
        _ = try await tunnel.start()
        await tunnel.stop()
        return nil
    } catch {
        return error
    }
}

/// Sends `payload` through the tunnel on a fresh connection and returns what came back.
/// Runs blocking socket work on its own thread so tests never block Swift's shared pool (the tunnel's async
/// host-key verifier needs it).
private func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    // DedicatedThread.run only throws what `body` throws.
    (try? await DedicatedThread.run(name: "test.blocking", body))!
}

private func roundTrip(port: Int, payload: [UInt8]) async throws -> [UInt8] {
    try await DedicatedThread.run(name: "test.client") {
        let fd = LocalSockets.connect(port: port, timeoutSeconds: 10)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        // Write and read concurrently so large payloads can't deadlock on full buffers.
        let writer = Thread { _ = LocalSockets.writeAll(fd, payload) }
        writer.start()
        return LocalSockets.read(fd, count: payload.count)
    }
}

/// An echo server that counts the connections it got.
private final class CountingEchoServer: Sendable {
    private final class Count: Sendable {
        let value = Mutex(0)
    }

    private let count = Count()
    private let server: TestTCPServer

    init() {
        let count = self.count
        server = TestTCPServer { client in
            count.value.withLock { $0 += 1 }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let got = read(client, &buffer, buffer.count)
                if got <= 0 || !LocalSockets.writeAll(client, Array(buffer[0..<got])) { break }
            }
            close(client)
        }
    }

    var port: Int { server.port }
    var connections: Int { count.value.withLock { $0 } }
    func stop() { server.stop() }
}

private func randomBytes(_ count: Int) -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
}

/// Sends `payload` on an open connection to the echo target and reads as much back, writing from a second thread so
/// neither direction can block the other.
private func exchange(_ fd: Int32, _ payload: [UInt8]) async -> [UInt8] {
    await blocking {
        Thread { _ = LocalSockets.writeAll(fd, payload) }.start()
        return LocalSockets.read(fd, count: payload.count)
    }
}

/// Writes numbered bytes until the tunnel stops taking them (nothing more goes in for a second), and returns what went
/// in. The socket is left blocking again for the reads that follow.
private func fillUntilStalled(_ fd: Int32) -> [UInt8] {
    let flags = fcntl(fd, F_GETFL)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    defer { _ = fcntl(fd, F_SETFL, flags) }
    var sent: [UInt8] = []
    let chunk = (0..<16 * 1024).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
    while sent.count < 64 * 1024 * 1024 {
        let written = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written > 0 {
            sent += chunk[0..<written]
            continue
        }
        var target = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if errno != EAGAIN || poll(&target, 1, 1_000) == 0 { break }
    }
    return sent
}

// Serialized: starting sshd blocks, and many concurrent starts can starve the shared thread pool under load.
@Suite(.tags(.integration, .ssh), .sshdAvailable, .serialized, .timeLimit(.minutes(1)), .spec("CONN-16"))
struct SSHTunnelSSHDTests {
    @Test("key auth: bytes round-trip through many concurrent forwarded connections")
    func forwardsConcurrentConnections() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let port = try await tunnel.start()
        guard case .ready(let readyPort, let hostKey) = tunnel.state else {
            Issue.record("not ready: \(tunnel.state)")
            return
        }
        #expect(readyPort == port)
        #expect(hostKey.fingerprint == sshd.keys.hostFingerprint)
        #expect(hostKey.algorithm == "ssh-ed25519")

        let payloads = (0..<12).map { index in randomBytes(index == 0 ? 1 : 96 * 1024 + index * 4099) }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for payload in payloads {
                group.addTask { try await roundTrip(port: port, payload: payload) == payload }
            }
            for try await matched in group { #expect(matched) }
        }
        // Connections come and go while the tunnel stays up.
        #expect(try await roundTrip(port: port, payload: Array("again".utf8)) == Array("again".utf8))

        await tunnel.stop()
        #expect(tunnel.state == .closed)
        #expect(await blocking { LocalSockets.connect(port: port, timeoutSeconds: 1) } < 0)
    }

    @Test("stopping with connections still open closes them")
    func stopWithOpenConnections() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let port = try await tunnel.start()
        let open = await blocking { (0..<3).map { _ in LocalSockets.connect(port: port) } }
        defer { open.forEach { close($0) } }
        #expect(await blocking { open.allSatisfy { LocalSockets.writeAll($0, [1, 2, 3]) } })
        #expect(
            await blocking { open.map { LocalSockets.read($0, count: 3) } } == Array(repeating: [1, 2, 3], count: 3))
        await tunnel.stop()
        #expect(await blocking { open.allSatisfy { LocalSockets.readsEOF($0) } })
    }

    @Test("an encrypted key file with the right passphrase works; a wrong passphrase is reported")
    func encryptedKey() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let right = SSHAuthentication.privateKey(.file(sshd.keys.encrypted), passphrase: sshd.keys.passphrase)
        #expect(await startError(try tunnelConfiguration(sshd, authentication: right, targetPort: echo.port)) == nil)

        let wrong = SSHAuthentication.privateKey(.file(sshd.keys.encrypted), passphrase: "nope")
        let error = await startError(try tunnelConfiguration(sshd, authentication: wrong, targetPort: echo.port))
        guard case .privateKeyUnreadable = error else {
            Issue.record("expected privateKeyUnreadable, got \(String(describing: error))")
            return
        }
    }

    @Test("an RSA key in legacy PEM format works")
    func rsaPEMKey() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let key = SSHAuthentication.privateKey(.contents(try Data(contentsOf: sshd.keys.rsaPEM)), passphrase: nil)
        #expect(await startError(try tunnelConfiguration(sshd, authentication: key, targetPort: echo.port)) == nil)
    }

    @Test("a key the server doesn't know is rejected as an authentication failure")
    func unauthorizedKey() async throws {
        let sshd = try await TestSSHD.start()
        let stranger = SSHAuthentication.privateKey(
            .contents(try Data(contentsOf: sshd.keys.stranger)), passphrase: nil)
        let error = await startError(try tunnelConfiguration(sshd, authentication: stranger, targetPort: 1))
        #expect(error == .authenticationFailed(username: NSUserName()))
    }

    @Test("a wrong password is rejected as an authentication failure")
    func wrongPassword() async throws {
        let sshd = try await TestSSHD.start()
        let error = await startError(
            try tunnelConfiguration(sshd, user: invalidUser, authentication: .password("wrong"), targetPort: 1))
        #expect(error == .authenticationFailed(username: invalidUser))
    }

    @Test("password auth falls back to keyboard-interactive on PAM servers")
    func keyboardInteractive() async throws {
        let sshd = try await TestSSHD.start(.keyboardInteractive)
        let error = await startError(
            try tunnelConfiguration(sshd, user: invalidUser, authentication: .password("wrong"), targetPort: 1))
        #expect(error == .authenticationFailed(username: invalidUser))
    }

    @Test("a sign-in method the server doesn't offer is reported with what it does offer")
    func methodUnavailable() async throws {
        let keysOnly = try await TestSSHD.start(.publicKeyOnly)
        let password = await startError(
            try tunnelConfiguration(keysOnly, user: invalidUser, authentication: .password("x"), targetPort: 1))
        #expect(password == .authenticationMethodUnavailable(offered: ["publickey"]))

        let passwordsOnly = try await TestSSHD.start(.passwordOnly)
        let key = await startError(try tunnelConfiguration(passwordsOnly, user: invalidUser, targetPort: 1))
        #expect(key == .authenticationMethodUnavailable(offered: ["password"]))
    }

    @Test("host key policies: pinned match, mismatch, verifier accept and reject")
    func hostKeyPolicies() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let pinned = try tunnelConfiguration(
            sshd, policy: .requireFingerprint(sshd.keys.hostFingerprint), targetPort: echo.port)
        #expect(await startError(pinned) == nil)

        let wrong = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let mismatch = await startError(
            try tunnelConfiguration(sshd, policy: .requireFingerprint(wrong), targetPort: echo.port))
        guard case .hostKeyMismatch(let expected, let actual) = mismatch else {
            Issue.record("expected hostKeyMismatch, got \(String(describing: mismatch))")
            return
        }
        #expect(expected == wrong)
        #expect(actual.fingerprint == sshd.keys.hostFingerprint)

        let accept = SSHHostKeyVerifier { key in key.algorithm == "ssh-ed25519" }
        #expect(await startError(try tunnelConfiguration(sshd, policy: .verify(accept), targetPort: echo.port)) == nil)

        let reject = SSHHostKeyVerifier { _ in false }
        let rejected = await startError(try tunnelConfiguration(sshd, policy: .verify(reject), targetPort: echo.port))
        guard case .hostKeyRejected(let key) = rejected else {
            Issue.record("expected hostKeyRejected, got \(String(describing: rejected))")
            return
        }
        #expect(key.fingerprint == sshd.keys.hostFingerprint)

        // A previously trusted key: the same key connects without asking; a different one fails closed.
        let neverAsked = SSHHostKeyVerifier { _ in
            Issue.record("a known key must not be asked about")
            return true
        }
        #expect(
            await startError(
                try tunnelConfiguration(
                    sshd, policy: .verify(neverAsked, previous: sshd.keys.hostFingerprint), targetPort: echo.port))
                == nil)
        let changed = await startError(
            try tunnelConfiguration(sshd, policy: .verify(neverAsked, previous: wrong), targetPort: echo.port))
        guard case .hostKeyMismatch(let previous, _) = changed else {
            Issue.record("expected hostKeyMismatch for a changed key, got \(String(describing: changed))")
            return
        }
        #expect(previous == wrong)
    }

    @Test("a server offering only weak algorithms is refused at the handshake")
    func weakAlgorithmsRefused() async throws {
        let sshd = try await TestSSHD.start(.legacyOnly)
        let error = await startError(try tunnelConfiguration(sshd, targetPort: 1))
        guard case .handshakeFailed? = error else {
            Issue.record("expected handshakeFailed, got \(String(describing: error))")
            return
        }
    }

    @Test("stop() while the verifier is still deciding cancels")
    func stopDuringVerification() async throws {
        let sshd = try await TestSSHD.start()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (asked, ask) = AsyncStream<Void>.makeStream()
        let verifier = SSHHostKeyVerifier { _ in
            ask.yield()
            for await _ in gate { break }
            return true
        }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, policy: .verify(verifier), targetPort: 1))
        async let result: Int = tunnel.start()
        for await _ in asked { break }  // the handshake is done and the "user" is deciding
        await tunnel.stop()
        open.yield()
        do {
            _ = try await result
            Issue.record("start() should have been cancelled")
        } catch {
            #expect(error as? SSHError == .cancelled)
        }
        #expect(tunnel.state == .closed)
    }

    @Test("a target the server can't reach closes that connection but keeps the tunnel up")
    func unreachableTarget() async throws {
        let sshd = try await TestSSHD.start()
        let tunnel = SSHTunnel(
            configuration: try tunnelConfiguration(sshd, targetPort: LocalSockets.unusedPort()))
        let port = try await tunnel.start()
        let fd = await blocking { LocalSockets.connect(port: port) }
        defer { close(fd) }
        #expect(fd >= 0)
        #expect(await blocking { LocalSockets.readsEOF(fd) })
        #expect(tunnel.state.localPort == port)
        await tunnel.stop()
    }

    @Test("keep-alives keep an idle tunnel healthy")
    func keepAlive() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(
            configuration: try tunnelConfiguration(sshd, targetPort: echo.port, keepAlive: .seconds(1)))
        let port = try await tunnel.start()
        try await Task.sleep(for: .milliseconds(2500))
        #expect(try await roundTrip(port: port, payload: [42]) == [42])
        await tunnel.stop()
    }

    @Test("losing the SSH server is reported as connectionLost")
    func serverGoesAway() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port, keepAlive: nil))
        let updates = tunnel.stateUpdates()
        _ = try await tunnel.start()
        sshd.killSessions()
        var last: SSHTunnelState?
        for await state in updates { last = state }
        guard case .failed(.connectionLost) = last else {
            Issue.record("expected connectionLost, got \(String(describing: last))")
            return
        }
    }

    @Test("losing the SSH server mid-transfer is reported as connectionLost")
    func serverGoesAwayWhileForwarding() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let updates = tunnel.stateUpdates()
        let port = try await tunnel.start()
        let fd = await blocking { LocalSockets.connect(port: port) }
        defer { close(fd) }
        #expect(await blocking { LocalSockets.writeAll(fd, [1, 2, 3]) })
        #expect(await blocking { LocalSockets.read(fd, count: 3) } == [1, 2, 3])  // the channel is open and in use
        sshd.killSessions()
        var last: SSHTunnelState?
        for await state in updates { last = state }
        guard case .failed(.connectionLost) = last else {
            Issue.record("expected connectionLost, got \(String(describing: last))")
            return
        }
    }

    @Test("a client that drops while its data is half-sent doesn't stall the tunnel for the next one")
    func clientDropsMidSend() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(
            configuration: try tunnelConfiguration(sshd, targetPort: echo.port, keepAlive: .seconds(1)))
        let port = try await tunnel.start()
        // A client that never reads, with room for little: the echo backs up and the tunnel holds some of it…
        let fd = await blocking { LocalSockets.connect(port: port, receiveBuffer: 4 * 1024) }
        #expect(await blocking { LocalSockets.writeAll(fd, randomBytes(1024 * 1024)) })
        #expect(await blocking { LocalSockets.waitForUnread(fd, atLeast: 2 * 1024) })
        // …when the server stops reading, and the tunnel's next packet to it goes out only in part.
        sshd.pauseSessions()
        #expect(await blocking { LocalSockets.writeUntilStalled(fd) })
        // The client vanishes; the tunnel notices when it next writes to it, with its packet still half-sent.
        await blocking { LocalSockets.reset(fd) }
        sshd.resumeSessions()
        let payload = randomBytes(200 * 1024)
        #expect(try await roundTrip(port: port, payload: payload) == payload)
        #expect(tunnel.state.localPort == port)
        await tunnel.stop()
    }

    @Test("a connection that downloaded and went idle, and an upload the server stopped reading, both carry on")
    func idleDownloadSurvivesStalledUpload() async throws {
        let sshd = try await TestSSHD.start()
        defer { sshd.resumeSessions() }
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let port = try await tunnel.start()
        // A: more than half a MiB down, so the next read on it has to top up its window; then it goes quiet.
        let idle = await blocking { LocalSockets.connect(port: port, timeoutSeconds: 10) }
        defer { close(idle) }
        let download = randomBytes(600 * 1024)
        #expect(await exchange(idle, download) == download)
        // B: uploads while the server is frozen until nothing more goes in, leaving the tunnel's packet half-sent.
        let upload = await blocking { LocalSockets.connect(port: port, timeoutSeconds: 10) }
        defer { close(upload) }
        #expect(await exchange(upload, [9]) == [9])  // its channel is open
        sshd.pauseSessions()
        let sent = await blocking { fillUntilStalled(upload) }
        sshd.resumeSessions()
        // Everything B sent comes back, and both connections go on with more round trips.
        #expect(await blocking { LocalSockets.read(upload, count: sent.count) } == sent)
        let next = randomBytes(64 * 1024)
        #expect(await exchange(idle, next) == next)
        #expect(await exchange(upload, next) == next)
        #expect(await exchange(idle, download) == download)
        #expect(tunnel.state.localPort == port)
        await tunnel.stop()
    }

    @Test("a client's EOF sent while the server isn't reading reaches the target once it reads again")
    func eofWhileServerFrozen() async throws {
        let sshd = try await TestSSHD.start()
        defer { sshd.resumeSessions() }
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let port = try await tunnel.start()
        let closing = await blocking { LocalSockets.connect(port: port, timeoutSeconds: 10) }
        defer { close(closing) }
        #expect(await exchange(closing, [1, 2, 3]) == [1, 2, 3])  // its channel is open
        let upload = await blocking { LocalSockets.connect(port: port, timeoutSeconds: 10) }
        defer { close(upload) }
        #expect(await exchange(upload, [9]) == [9])
        // The server stops reading and an upload fills the tunnel's socket to it, so there's no room for an EOF…
        sshd.pauseSessions()
        let sent = await blocking { fillUntilStalled(upload) }
        // …when the other client sends its last bytes and half-closes.
        #expect(await blocking { LocalSockets.writeAll(closing, [4, 5]) && shutdown(closing, SHUT_WR) == 0 })
        sshd.resumeSessions()
        // The target gets both: it echoes the bytes, sees the EOF and closes, and the client sees all of that.
        #expect(await blocking { LocalSockets.read(closing, count: 2) } == [4, 5])
        #expect(await blocking { LocalSockets.readsEOF(closing) })
        #expect(await blocking { LocalSockets.read(upload, count: sent.count) } == sent)
        #expect(tunnel.state.localPort == port)
        await tunnel.stop()
    }

    @Test("stopping while the server isn't reading still closes and frees the session")
    func stopWhileServerFrozen() async throws {
        let sshd = try await TestSSHD.start()
        defer { sshd.resumeSessions() }
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: echo.port))
        let port = try await tunnel.start()
        let unfreed = SSHTunnelEngine.unfreedSessions.withLock { $0 }
        let fd = await blocking { LocalSockets.connect(port: port, receiveBuffer: 4 * 1024) }
        defer { close(fd) }
        #expect(await blocking { LocalSockets.writeAll(fd, randomBytes(1024 * 1024)) })
        #expect(await blocking { LocalSockets.waitForUnread(fd, atLeast: 2 * 1024) })
        // The server stops reading with the tunnel's packet to it half-sent; the stop gives up on that packet.
        sshd.pauseSessions()
        #expect(await blocking { LocalSockets.writeUntilStalled(fd) })
        let clock = ContinuousClock()
        let elapsed = await clock.measure { await tunnel.stop() }
        #expect(tunnel.state == .closed)
        #expect(elapsed < .seconds(5))
        #expect(SSHTunnelEngine.unfreedSessions.withLock { $0 } == unfreed)
    }

    @Test("a forwarding request the server never answers fails the tunnel, even with keep-alives off")
    func unansweredChannelOpen() async throws {
        let sshd = try await TestSSHD.start()
        defer { sshd.resumeSessions() }
        var configuration = try tunnelConfiguration(sshd, targetPort: 1, keepAlive: nil)
        configuration.connectTimeout = .seconds(2)
        let tunnel = SSHTunnel(configuration: configuration)
        let updates = tunnel.stateUpdates()
        let port = try await tunnel.start()
        sshd.pauseSessions()
        let fd = await blocking { LocalSockets.connect(port: port) }
        defer { close(fd) }
        var last: SSHTunnelState?
        for await state in updates { last = state }
        guard case .failed(.connectionLost) = last else {
            Issue.record("expected connectionLost, got \(String(describing: last))")
            return
        }
    }

    @Test("a shared listener outlives each tunnel on it, so a replacement serves the same port")
    func sharedListenerAcrossTunnels() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let listener = try SSHLocalListener()
        defer { listener.close() }
        var configuration = try tunnelConfiguration(sshd, targetPort: echo.port, keepAlive: nil)
        configuration.listener = listener
        configuration.localPort = LocalSockets.unusedPort()  // ignored: the listener decides the port

        let first = SSHTunnel(configuration: configuration)
        let updates = first.stateUpdates()
        #expect(try await first.start() == listener.port)
        #expect(try await roundTrip(port: listener.port, payload: [1, 2, 3]) == [1, 2, 3])
        sshd.killSessions()
        for await _ in updates {}
        guard case .failed(.connectionLost) = first.state else {
            Issue.record("expected connectionLost, got \(first.state)")
            return
        }
        // The port is still taken: a client connecting now waits for the replacement instead of reaching anyone else.
        let waiting = await blocking { LocalSockets.connect(port: listener.port) }
        defer { close(waiting) }
        #expect(waiting >= 0)

        let second = SSHTunnel(configuration: configuration)
        #expect(try await second.start() == listener.port)
        #expect(await blocking { LocalSockets.writeAll(waiting, [4, 5]) })
        #expect(await blocking { LocalSockets.read(waiting, count: 2) } == [4, 5])
        await second.stop()
        #expect(listener.isOpen)

        listener.close()
        #expect(await blocking { LocalSockets.connect(port: listener.port, timeoutSeconds: 1) } < 0)
        // A tunnel handed a closed listener says so instead of accepting on a stale descriptor.
        #expect(await startError(configuration) == .localListenerFailed(port: listener.port, errno: EBADF))
    }

    @Test("another process's connection to the forwarded port is closed before reaching the target; ours goes through")
    func onlyThisProcessIsForwarded() async throws {
        let sshd = try await TestSSHD.start()
        let target = CountingEchoServer()
        defer { target.stop() }
        let tunnel = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: target.port))
        let port = try await tunnel.start()
        // nc connects (status 0) and is disconnected with nothing back: forwarded, the target would echo "ping".
        let other = await (try Netcat(port: port, sending: "ping")).result()
        #expect(other == Netcat.Result(printed: "", status: 0))
        #expect(try await roundTrip(port: port, payload: [1, 2, 3]) == [1, 2, 3])
        #expect(target.connections == 1)  // only this process's connection reached it
        #expect(tunnel.state.localPort == port)
        await tunnel.stop()
    }

    @Test("a tunnel accepts on its own copy of a shared listener: closing the listener early keeps its port until then")
    func listenerClosedUnderRunningTunnel() async throws {
        let sshd = try await TestSSHD.start()
        let echo = TestTCPServer.echo()
        defer { echo.stop() }
        let listener = try SSHLocalListener()
        var configuration = try tunnelConfiguration(sshd, targetPort: echo.port, keepAlive: nil)
        configuration.listener = listener
        let tunnel = SSHTunnel(configuration: configuration)
        let port = try await tunnel.start()
        listener.close()
        // The tunnel still serves its port: the listener's own descriptor is gone, and its number may already belong
        // to another socket, whose connections the tunnel must never take.
        let (decoy, decoyPort) = LocalSockets.listener()
        defer { close(decoy) }
        let decoyClient = await blocking { LocalSockets.connect(port: decoyPort) }
        defer { close(decoyClient) }
        #expect(try await roundTrip(port: port, payload: [1, 2, 3]) == [1, 2, 3])
        #expect(await blocking { LocalSockets.waitForConnection(on: decoy, timeoutSeconds: 5) })
        await tunnel.stop()
        #expect(await blocking { LocalSockets.connect(port: port, timeoutSeconds: 1) } < 0)
    }

    @Test("a fixed local port that is taken is reported")
    func localPortInUse() async throws {
        let sshd = try await TestSSHD.start()
        let (taken, port) = LocalSockets.listener()
        defer { close(taken) }
        var configuration = try tunnelConfiguration(sshd, targetPort: 1)
        configuration.localPort = port
        #expect(await startError(configuration) == .localListenerFailed(port: port, errno: EADDRINUSE))
    }

    @Test("dropping a ready tunnel shuts it down")
    func deinitStops() async throws {
        let sshd = try await TestSSHD.start()
        var tunnel: SSHTunnel? = SSHTunnel(configuration: try tunnelConfiguration(sshd, targetPort: 1))
        let port = try await tunnel?.start()
        let updates = tunnel?.stateUpdates()
        tunnel = nil
        var last: SSHTunnelState?
        if let updates { for await state in updates { last = state } }
        #expect(last == .closed)
        #expect(await blocking { LocalSockets.connect(port: port ?? 0, timeoutSeconds: 1) } < 0)
    }
}
