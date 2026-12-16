import Darwin
import Foundation
import Synchronization

/// Blocking loopback socket helpers for tests (run off the cooperative pool via `DedicatedThread` or plain threads).
public enum LocalSockets {
    /// A port that nothing listens on right now (bound, read back, then released).
    public static func unusedPort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = loopback(port: 0)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return port(of: fd)
    }

    public static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        return address
    }

    public static func port(of fd: Int32) -> Int {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// An IPv6-only listening socket on `[::1]:port`, as another app can hold while 127.0.0.1 is free; -1 when it
    /// can't bind.
    public static func ipv6Listener(port: UInt16) -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// A listening loopback socket on `port`, or an ephemeral one.
    public static func listener(port: Int = 0) -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = loopback(port: port)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 64)
        return (fd, Self.port(of: fd))
    }

    /// A blocking client connection, or -1. `receiveBuffer` shrinks the socket's receive buffer (set before connecting,
    /// so the window it advertises stays small).
    public static func connect(port: Int, timeoutSeconds: Int = 5, receiveBuffer: Int32? = nil) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if var size = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = loopback(port: port)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if status != 0 {
            close(fd)
            return -1
        }
        return fd
    }

    public static func writeAll(_ fd: Int32, _ data: [UInt8]) -> Bool {
        var offset = 0
        while offset < data.count {
            let written = data[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written <= 0 { return false }
            offset += written
        }
        return true
    }

    /// Reads exactly `count` bytes, or fewer if the peer closes or the receive timeout hits.
    public static func read(_ fd: Int32, count: Int) -> [UInt8] {
        var result = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count < count {
            let got = Darwin.read(fd, &buffer, min(buffer.count, count - result.count))
            if got <= 0 { break }
            result += buffer[0..<got]
        }
        return result
    }

    /// Whether the peer closed the connection (EOF) within the receive timeout.
    public static func readsEOF(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return Darwin.read(fd, &byte, 1) == 0
    }

    /// Writes until the peer stops taking data: nothing more goes in for a second. False if 64 MB went in first.
    public static func writeUntilStalled(_ fd: Int32) -> Bool {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x2A, count: 64 * 1024)
        var total = 0
        while total < 64 * 1024 * 1024 {
            let written = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                total += written
                continue
            }
            guard errno == EAGAIN else { return false }
            var target = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&target, 1, 1_000) == 0 { return true }
        }
        return false
    }

    /// Waits until at least `count` bytes sit unread in the socket (up to `timeoutSeconds`).
    public static func waitForUnread(_ fd: Int32, atLeast count: Int32, timeoutSeconds: Int32 = 10) -> Bool {
        var peek = [UInt8](repeating: 0, count: Int(count))
        for _ in 0..<(timeoutSeconds * 100) {
            if recv(fd, &peek, peek.count, MSG_PEEK | MSG_DONTWAIT) >= Int(count) { return true }
            var target = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&target, 1, 10)
        }
        return false
    }

    /// Waits until a connection is waiting on the listening socket `fd`, or `timeoutSeconds` pass. Whether one is.
    public static func waitForConnection(on fd: Int32, timeoutSeconds: Int32 = 10) -> Bool {
        var target = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&target, 1, timeoutSeconds * 1_000) == 1 && target.revents & Int16(POLLIN) != 0
    }

    /// Closes with a reset (RST) instead of a FIN, like a client that crashed.
    public static func reset(_ fd: Int32) {
        var abort = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &abort, socklen_t(MemoryLayout<linger>.size))
        close(fd)
    }
}

/// A TCP server on 127.0.0.1 that runs `handler` for each connection on its own thread.
public final class TestTCPServer: Sendable {
    public let fd: Int32
    public let port: Int
    private let stopped = Mutex(false)

    public init(handler: @escaping @Sendable (Int32) -> Void) {
        (fd, port) = LocalSockets.listener()
        let fd = self.fd
        let thread = Thread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread { handler(client) }.start()
            }
        }
        thread.start()
    }

    /// Echoes every byte back until the client closes.
    public static func echo() -> TestTCPServer {
        TestTCPServer { client in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let got = read(client, &buffer, buffer.count)
                if got <= 0 { break }
                if !LocalSockets.writeAll(client, Array(buffer[0..<got])) { break }
            }
            close(client)
        }
    }

    public func stop() {
        let first = stopped.withLock { stopped in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    deinit { stop() }
}

/// A TCP proxy on 127.0.0.1 to another local port, for tests that take a server away and bring it back: `stop()`
/// closes the listener and resets every forwarded connection, and a new proxy can listen on the same port.
public final class TestTCPProxy: Sendable {
    /// Shared with the proxy's threads (a `Mutex` can't be copied into their closures).
    private final class State: Sendable {
        let mutex = Mutex((stopped: false, sockets: Set<Int32>()))
    }

    public let port: Int
    private let listener: Int32
    private let state = State()

    public init(to target: Int, port: Int = 0) {
        (listener, self.port) = LocalSockets.listener(port: port)
        let listener = self.listener
        let state = self.state
        Thread {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                let upstream = LocalSockets.connect(port: target, timeoutSeconds: 0)  // no read timeout
                guard upstream >= 0 else {
                    close(client)
                    continue
                }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let accepted = state.mutex.withLock { state -> Bool in
                    guard !state.stopped else { return false }
                    state.sockets.formUnion([client, upstream])
                    return true
                }
                guard accepted else {
                    close(client)
                    close(upstream)
                    return
                }
                let done = DispatchGroup()
                for (from, to) in [(client, upstream), (upstream, client)] {
                    done.enter()
                    Thread {
                        Self.pump(from: from, to: to)
                        done.leave()
                    }.start()
                }
                Thread {
                    done.wait()
                    state.mutex.withLock { $0.sockets.subtract([client, upstream]) }
                    close(client)
                    close(upstream)
                }.start()
            }
        }.start()
    }

    /// Copies bytes until either side closes, then shuts both down so the other direction ends too.
    private static func pump(from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let got = read(from, &buffer, buffer.count)
            if got <= 0 || !LocalSockets.writeAll(to, Array(buffer[0..<got])) { break }
        }
        shutdown(from, SHUT_RDWR)
        shutdown(to, SHUT_RDWR)
    }

    /// Stops listening and resets every forwarded connection (their threads close them).
    public func stop() {
        let sockets = state.mutex.withLock { state -> Set<Int32>? in
            guard !state.stopped else { return nil }
            state.stopped = true
            return state.sockets
        }
        guard let sockets else { return }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        for socket in sockets { shutdown(socket, SHUT_RDWR) }
    }

    deinit { stop() }
}
