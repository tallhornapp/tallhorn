import Darwin
import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

// Connection-phase failures against loopback stand-ins for an SSH server; no sshd needed.

private func configuration(
    port: Int, host: String = "127.0.0.1", timeout: Duration = .seconds(5),
    policy: SSHHostKeyPolicy = .trustOnFirstUse
) -> SSHTunnelConfiguration {
    SSHTunnelConfiguration(
        host: host, port: port, username: "nobody", authentication: .password("secret"), hostKeyPolicy: policy,
        targetHost: "127.0.0.1", targetPort: 27017, connectTimeout: timeout)
}

private func startError(_ tunnel: SSHTunnel) async -> SSHError? {
    do {
        _ = try await tunnel.start()
        return nil
    } catch {
        return error
    }
}

@Test("nothing listening on the SSH port is reported as refused", .spec("CONN-16"), .timeLimit(.minutes(1)))
func tunnelConnectionRefused() async {
    let port = LocalSockets.unusedPort()
    let tunnel = SSHTunnel(configuration: configuration(port: port))
    let updates = tunnel.stateUpdates()
    #expect(await startError(tunnel) == .connectionRefused(host: "127.0.0.1", port: port))
    var seen: [SSHTunnelState] = []
    for await state in updates { seen.append(state) }
    #expect(seen == [.idle, .connecting, .failed(.connectionRefused(host: "127.0.0.1", port: port))])
    #expect(tunnel.state.isTerminal)
}

@Test("an unknown host name is reported as not found", .spec("CONN-16"), .timeLimit(.minutes(1)))
func tunnelHostNotFound() async {
    let tunnel = SSHTunnel(configuration: configuration(port: 22, host: "no-such-host.invalid"))
    #expect(await startError(tunnel) == .hostNotFound(host: "no-such-host.invalid"))
}

@Test("a server that never speaks SSH times out", .spec("CONN-16"), .timeLimit(.minutes(1)))
func tunnelHandshakeTimeout() async {
    let (fd, port) = LocalSockets.listener()  // accepts via the backlog but never answers
    defer { close(fd) }
    let tunnel = SSHTunnel(configuration: configuration(port: port, timeout: .milliseconds(300)))
    #expect(await startError(tunnel) == .timedOut(host: "127.0.0.1"))
}

@Test("a server that isn't SSH fails the handshake", .spec("CONN-16"), .timeLimit(.minutes(1)))
func tunnelHandshakeGarbage() async {
    let server = TestTCPServer { client in
        _ = LocalSockets.writeAll(client, Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8))
        close(client)
    }
    defer { server.stop() }
    let error = await startError(SSHTunnel(configuration: configuration(port: server.port)))
    guard case .handshakeFailed = error else {
        Issue.record("expected handshakeFailed, got \(String(describing: error))")
        return
    }
}

@Test("stop() during the handshake cancels promptly and ends closed", .timeLimit(.minutes(1)))
func tunnelStopWhileConnecting() async {
    let (fd, port) = LocalSockets.listener()
    defer { close(fd) }
    let tunnel = SSHTunnel(configuration: configuration(port: port, timeout: .seconds(30)))
    async let error = startError(tunnel)
    for await state in tunnel.stateUpdates() where state == .connecting { break }
    let clock = ContinuousClock()
    let elapsed = await clock.measure { await tunnel.stop() }
    #expect(await error == .cancelled)
    #expect(tunnel.state == .closed)
    #expect(elapsed < .seconds(5))
}

@Test(
    "stop() from a task that's already cancelled still returns only once the tunnel has closed", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func tunnelStopFromCancelledTask() async {
    let (fd, port) = LocalSockets.listener()  // accepts via the backlog but never speaks SSH
    defer { close(fd) }
    let tunnel = SSHTunnel(configuration: configuration(port: port, timeout: .seconds(30)))
    let starting = Task { await startError(tunnel) }
    for await state in tunnel.stateUpdates() where state == .connecting { break }
    // The caller goes on to free what the tunnel uses (its listener, a key file's access) once stop() returns.
    let stateAfterStop = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        await tunnel.stop()
        return tunnel.state
    }.value
    #expect(stateAfterStop == .closed)
    #expect(await starting.value == .cancelled)
}

@Test("cancelling the task awaiting start() stops the tunnel", .timeLimit(.minutes(1)))
func tunnelTaskCancellation() async {
    let (fd, port) = LocalSockets.listener()
    defer { close(fd) }
    let tunnel = SSHTunnel(configuration: configuration(port: port, timeout: .seconds(30)))
    let task = Task { await startError(tunnel) }
    for await state in tunnel.stateUpdates() where state == .connecting { break }
    task.cancel()
    #expect(await task.value == .cancelled)
    for await _ in tunnel.stateUpdates() {}
    #expect(tunnel.state == .closed)
}

@Test("a tunnel stopped before it starts never connects, and start() then reports cancelled", .timeLimit(.minutes(1)))
func tunnelStopBeforeStart() async {
    let tunnel = SSHTunnel(configuration: configuration(port: LocalSockets.unusedPort()))
    await tunnel.stop()
    #expect(tunnel.state == .closed)
    #expect(await startError(tunnel) == .cancelled)
    await tunnel.stop()  // idempotent
}

@Test("a second start() joins the first attempt", .timeLimit(.minutes(1)))
func tunnelStartTwice() async {
    let port = LocalSockets.unusedPort()
    let tunnel = SSHTunnel(configuration: configuration(port: port))
    async let first = startError(tunnel)
    async let second = startError(tunnel)
    let expected = SSHError.connectionRefused(host: "127.0.0.1", port: port)
    #expect(await first == expected)
    #expect(await second == expected)
}

/// An address that silently drops packets: macOS routes all of 127/8 to the loopback interface, but only 127.0.0.1 is
/// there to answer. (A listener with a full backlog isn't silent: macOS 27 completes the connections anyway.)
private let silentHost = "127.0.0.2"

@Test("each resolved address gets its own share of the connect deadline", .spec("CONN-16"), .timeLimit(.minutes(1)))
func connectMovesOnFromASilentAddress() throws {
    let refused = LocalSockets.unusedPort()
    let engine = SSHTunnelEngine(
        configuration: configuration(port: 22, timeout: .seconds(2)), broadcaster: SSHStateBroadcaster())
    let addresses =
        try SSHTunnelEngine.resolve(host: silentHost, port: 22)
        + SSHTunnelEngine.resolve(host: "127.0.0.1", port: refused)
    // The silent address times out after its share; the next one answers (here: refuses) instead of never being tried.
    #expect(throws: SSHError.connectionRefused(host: "127.0.0.1", port: 22)) {
        _ = try engine.connect(to: addresses, until: .now + .seconds(2))
    }
    #expect(throws: SSHError.timedOut(host: "127.0.0.1")) {
        _ = try engine.connect(to: Array(addresses.prefix(1)), until: .now + .milliseconds(300))
    }
}

@Test(
    "the SSH socket notices a server that vanished without closing the connection", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func deadPeerDetection() {
    #expect(SSHTunnelEngine.deadPeerSettings(keepAlive: .seconds(15)) == (15, 5, 3, 45))
    #expect(SSHTunnelEngine.deadPeerSettings(keepAlive: nil) == (60, 5, 3, 180))
    #expect(SSHTunnelEngine.deadPeerSettings(keepAlive: .seconds(1)) == (1, 5, 3, 30))
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    defer { close(fd) }
    #expect(SSHTunnelEngine.watchingForDeadPeer(fd, keepAlive: .seconds(15)) == fd)
    func option(_ level: Int32, _ name: Int32) -> Int32 {
        var value: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, level, name, &value, &size)
        return value
    }
    #expect(option(SOL_SOCKET, SO_KEEPALIVE) != 0)
    #expect(option(IPPROTO_TCP, TCP_KEEPALIVE) == 15)
    #expect(option(IPPROTO_TCP, TCP_KEEPINTVL) == 5)
    #expect(option(IPPROTO_TCP, TCP_KEEPCNT) == 3)
    #expect(option(IPPROTO_TCP, TCP_RXT_CONNDROPTIME) == 45)
}
