import Darwin
import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

@Test("a shared listener holds its loopback port until it's closed", .spec("CONN-16"), .timeLimit(.minutes(1)))
func sharedListenerHoldsItsPort() throws {
    let listener = try SSHLocalListener()
    #expect(listener.port > 0 && listener.isOpen)
    // Nothing accepts yet: a client waits in the backlog instead of being refused.
    let waiting = LocalSockets.connect(port: listener.port, timeoutSeconds: 1)
    #expect(waiting >= 0)
    close(waiting)
    // No other socket can take the port meanwhile.
    #expect(throws: SSHError.localListenerFailed(port: listener.port, errno: EADDRINUSE)) {
        _ = try SSHLocalListener(port: listener.port)
    }
    listener.close()
    listener.close()  // only the first call does anything
    #expect(!listener.isOpen && listener.fileDescriptor == nil)
    #expect(LocalSockets.connect(port: listener.port, timeoutSeconds: 1) < 0)
}

private func makeSocket(family: Int32, options: [Int32]) -> Int32 {
    let fd = Darwin.socket(family, SOCK_STREAM, IPPROTO_TCP)
    var on: Int32 = 1
    for option in options { setsockopt(fd, SOL_SOCKET, option, &on, socklen_t(MemoryLayout<Int32>.size)) }
    return fd
}

/// Binds and listens: 0, or the error that stopped it.
private func bindAndListen(_ fd: Int32, on address: sockaddr_in) -> Int32 {
    var address = address
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0 else { return errno }
    return Darwin.listen(fd, 16) == 0 ? 0 : errno
}

@Test(
    "while the listener is open no other socket can bind its address, whatever reuse options it sets",
    .spec("CONN-16"), .timeLimit(.minutes(1)))
func listenerAddressCantBeTaken() throws {
    let listener = try SSHLocalListener()
    defer { listener.close() }
    let address = LocalSockets.loopback(port: listener.port)
    for options in [[], [SO_REUSEADDR], [SO_REUSEPORT], [SO_REUSEADDR, SO_REUSEPORT]] {
        let intruder = makeSocket(family: AF_INET, options: options)
        defer { close(intruder) }
        #expect(bindAndListen(intruder, on: address) == EADDRINUSE, "options \(options)")
    }

    // macOS does let a socket bind the same port on the wildcard address (with SO_REUSEADDR or SO_REUSEPORT), or on
    // IPv6. Neither gets connections made to 127.0.0.1, the only address a tunnel's client uses: the more specific
    // binding wins.
    var wildcard = address
    wildcard.sin_addr.s_addr = in_addr_t(INADDR_ANY).bigEndian
    let anyAddress = makeSocket(family: AF_INET, options: [SO_REUSEADDR, SO_REUSEPORT])
    defer { close(anyAddress) }
    let anyAddressListens = bindAndListen(anyAddress, on: wildcard) == 0
    let anyIPv6 = makeSocket(family: AF_INET6, options: [SO_REUSEADDR, SO_REUSEPORT])
    defer { close(anyIPv6) }
    var both: Int32 = 0  // IPv4 too, through mapped addresses
    setsockopt(anyIPv6, IPPROTO_IPV6, IPV6_V6ONLY, &both, socklen_t(MemoryLayout<Int32>.size))
    var address6 = sockaddr_in6()
    address6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    address6.sin6_family = sa_family_t(AF_INET6)
    address6.sin6_port = in_port_t(UInt16(listener.port)).bigEndian
    let bound6 = withUnsafePointer(to: &address6) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(anyIPv6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    let anyIPv6Listens = bound6 == 0 && Darwin.listen(anyIPv6, 16) == 0

    let client = LocalSockets.connect(port: listener.port)
    defer { close(client) }
    #expect(client >= 0)
    let listenerFD = try #require(listener.fileDescriptor)
    #expect(LocalSockets.waitForConnection(on: listenerFD, timeoutSeconds: 5))
    // A connection lands on exactly one listening socket: the listener has it, so the others don't.
    if anyAddressListens { #expect(!LocalSockets.waitForConnection(on: anyAddress, timeoutSeconds: 0)) }
    if anyIPv6Listens { #expect(!LocalSockets.waitForConnection(on: anyIPv6, timeoutSeconds: 0)) }
}

@Test("listeners are equal only to themselves, and a configuration keeps the one it was given", .timeLimit(.minutes(1)))
func sharedListenerIdentity() throws {
    let first = try SSHLocalListener()
    let second = try SSHLocalListener()
    defer {
        first.close()
        second.close()
    }
    #expect(first == first && first != second)
    #expect(Set([first, first, second]).count == 2)
    var configuration = SSHTunnelConfiguration(
        host: "h", username: "u", authentication: .password("p"), hostKeyPolicy: .trustOnFirstUse,
        targetHost: "t", targetPort: 1, listener: first)
    #expect(configuration.listener === first)
    configuration.listener = nil
    #expect(configuration.listener == nil)
}
