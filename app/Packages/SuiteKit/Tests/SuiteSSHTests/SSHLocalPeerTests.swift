import Darwin
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import SuiteSSH

private let loopback = UInt32(INADDR_LOOPBACK)
private let listenerEnd = TCPEndpoint(address: loopback, port: 40_000)
private let clientEnd = TCPEndpoint(address: loopback, port: 51_000)

private func isOwn(_ sockets: [OwnTCPSocket], accepted: Int32 = 20) -> Bool {
    LocalPeer.isOwnConnection(client: clientEnd, listener: listenerEnd, accepted: accepted, among: sockets)
}

/// Runs blocking socket work on its own thread, off Swift's shared pool.
private func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    // DedicatedThread.run only throws what `body` throws.
    (try? await DedicatedThread.run(name: "test.blocking", body))!
}

@Test(
    "a connection is this process's only when one of its own sockets is that connection's client end",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func ownConnectionMatching() {
    let client = OwnTCPSocket(fd: 12, local: clientEnd, remote: listenerEnd)
    #expect(isOwn([client]))
    #expect(!isOwn([]))
    // The accepted socket is the connection's server end, never its client.
    #expect(!isOwn([client], accepted: 12))
    #expect(!isOwn([OwnTCPSocket(fd: 13, local: listenerEnd, remote: clientEnd)]))
    // The same client port connected anywhere else, or another port connected here, is another connection.
    let elsewhere = [
        OwnTCPSocket(fd: 14, local: clientEnd, remote: TCPEndpoint(address: loopback, port: 40_001)),
        OwnTCPSocket(fd: 15, local: clientEnd, remote: TCPEndpoint(address: 0x0A00_0001, port: 40_000)),
        OwnTCPSocket(fd: 16, local: TCPEndpoint(address: loopback, port: 51_001), remote: listenerEnd),
        OwnTCPSocket(fd: 17, local: TCPEndpoint(address: 0x0A00_0002, port: 51_000), remote: listenerEnd),
    ]
    #expect(!isOwn(elsewhere))
    #expect(isOwn(elsewhere + [client]))
    // libproc's ports are network-order values in an Int32.
    #expect(LocalPeer.port(Int32(UInt16(51_000).bigEndian)) == 51_000)
}

@Test("libproc lists this process's TCP sockets with both ends", .spec("CONN-16"), .timeLimit(.minutes(1)))
func ownSocketsAreListed() throws {
    let listener = try SSHLocalListener()
    defer { listener.close() }
    let client = LocalSockets.connect(port: listener.port)
    defer { close(client) }
    try #require(client >= 0)
    let listenerFD = try #require(listener.fileDescriptor)
    try #require(LocalSockets.waitForConnection(on: listenerFD))
    let server = accept(listenerFD, nil, nil)
    defer { close(server) }
    let clientEnd = TCPEndpoint(boundTo: client)
    let listenerEnd = TCPEndpoint(boundTo: listenerFD)
    #expect(listenerEnd == TCPEndpoint(address: loopback, port: UInt16(listener.port)))
    let sockets = LocalPeer.ownTCPSockets()
    #expect(sockets.contains(OwnTCPSocket(fd: client, local: clientEnd, remote: listenerEnd)))
    #expect(sockets.contains(OwnTCPSocket(fd: server, local: listenerEnd, remote: clientEnd)))
    #expect(LocalPeer.isFromThisProcess(accepted: server, client: clientEnd, listener: listenerEnd))
}

@Test(
    "a descriptor listing that fills its buffer is taken again with more room, and given up on if it never fits",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func descriptorListingRetries() throws {
    let listener = try SSHLocalListener()  // a descriptor this process certainly has
    defer { listener.close() }
    let fd = try #require(listener.fileDescriptor)
    let all = LocalPeer.descriptors(of: getpid())
    #expect(all.contains { $0.proc_fd == fd })
    // Room for about a quarter: the first listings come back full, a later one has room for all of them.
    let retried = LocalPeer.descriptors(of: getpid(), capacity: max(1, all.count / 4))
    #expect(retried.contains { $0.proc_fd == fd })
    // Room for one, doubled three times, is never enough: nothing is listed, so no connection would be let through.
    if all.count > 16 {
        #expect(LocalPeer.descriptors(of: getpid(), capacity: 1).isEmpty)
    }
}

@Test(
    "only this process's connections are accepted; another process's is closed at once, unless any may connect",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func acceptsOnlyThisProcess() async throws {
    let listener = try SSHLocalListener()
    defer { listener.close() }
    let fd = try #require(listener.fileDescriptor)
    let endpoint = TCPEndpoint(boundTo: fd)
    #expect(SSHTunnelEngine.acceptNext(on: fd, at: endpoint, allowing: .thisProcess) == .nothingWaiting)

    let client = LocalSockets.connect(port: listener.port)
    defer { close(client) }
    #expect(await blocking { LocalSockets.waitForConnection(on: fd) })
    let mine = SSHTunnelEngine.acceptNext(on: fd, at: endpoint, allowing: .thisProcess)
    #expect(mine == .connection(fd: acceptedFD(mine), sourcePort: Int32(TCPEndpoint(boundTo: client).port)))
    close(acceptedFD(mine))

    // Another process: disconnected before anything is read from it, so it gets nothing back and exits at once.
    let refused = try Netcat(port: listener.port, sending: "ping")
    #expect(await blocking { LocalSockets.waitForConnection(on: fd) })
    #expect(SSHTunnelEngine.acceptNext(on: fd, at: endpoint, allowing: .thisProcess) == .refused)
    #expect(await refused.result() == Netcat.Result(printed: "", status: 0))

    // Allowed: its connection is accepted like any other.
    let allowed = try Netcat(port: listener.port, sending: "ping")
    #expect(await blocking { LocalSockets.waitForConnection(on: fd) })
    let theirs = SSHTunnelEngine.acceptNext(on: fd, at: endpoint, allowing: .anyLocalProcess)
    let theirsFD = acceptedFD(theirs)
    #expect(theirsFD >= 0)
    blockingWithTimeout(theirsFD)
    #expect(await blocking { LocalSockets.read(theirsFD, count: 4) } == Array("ping".utf8))
    close(theirsFD)
    #expect(await allowed.result() == Netcat.Result(printed: "", status: 0))
}

private func acceptedFD(_ accepted: SSHTunnelEngine.Accepted) -> Int32 {
    if case .connection(let fd, _) = accepted { fd } else { -1 }
}

/// An accepted socket inherits the listener's non-blocking mode: reads wait instead, for at most 5 s.
private func blockingWithTimeout(_ fd: Int32) {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
}

@Test(
    "a tunnel's copy of a shared listener keeps the port bound after the listener closes, until it closes too",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func listenerCopies() throws {
    let listener = try SSHLocalListener()
    let copy = try listener.duplicateDescriptor()
    #expect(copy >= 0 && copy != listener.fileDescriptor)
    #expect(TCPEndpoint(boundTo: copy).port == UInt16(listener.port))
    #expect(fcntl(copy, F_GETFD) & FD_CLOEXEC != 0)  // not inherited by child processes
    listener.close()
    #expect(!listener.isOpen)
    let waiting = LocalSockets.connect(port: listener.port, timeoutSeconds: 1)
    #expect(waiting >= 0)  // still bound: it waits for whoever accepts on the copy
    close(waiting)
    close(copy)
    #expect(LocalSockets.connect(port: listener.port, timeoutSeconds: 1) < 0)
    #expect(throws: SSHError.localListenerFailed(port: listener.port, errno: EBADF)) {
        _ = try listener.duplicateDescriptor()
    }
}

@Test("tunnels allow only this process by default", .spec("CONN-16"), .timeLimit(.minutes(1)))
func onlyThisProcessByDefault() {
    var configuration = SSHTunnelConfiguration(
        host: "h", username: "u", authentication: .password("p"), hostKeyPolicy: .trustOnFirstUse,
        targetHost: "t", targetPort: 1)
    #expect(configuration.allowedClients == .thisProcess)
    configuration.allowedClients = .anyLocalProcess
    #expect(configuration.allowedClients == .anyLocalProcess)
    let anyone = SSHTunnelConfiguration(
        host: "h", username: "u", authentication: .password("p"), hostKeyPolicy: .trustOnFirstUse,
        targetHost: "t", targetPort: 1, allowedClients: .anyLocalProcess)
    #expect(anyone == configuration)
}
