import Darwin
import Foundation
import Synchronization

/// A POSIX error from a socket call.
struct SocketError: Error, Sendable, CustomStringConvertible {
    var call: String
    var code: Int32

    init(_ call: String, code: Int32 = errno) {
        self.call = call
        self.code = code
    }

    var description: String { "\(call): \(String(cString: strerror(code)))" }
}

/// A non-blocking TCP listening socket bound to one loopback address, accepting on a
/// `DispatchSource`.
final class ListeningSocket: Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let queue: DispatchQueue
    /// Signalled once the descriptor is closed: right away for a socket that never started, else by the source's cancel
    /// handler on `queue`.
    private let closed = DispatchGroup()

    private enum Phase {
        case idle
        case accepting(any DispatchSourceRead)
        case cancelled
    }
    /// The source exists only once accepting starts: libdispatch traps on releasing one that was never resumed
    /// ("Release of an inactive object"), so a socket cancelled before `start` (the other address family failed to
    /// bind) crashed the app, and its cancel handler, which closes the socket, never ran.
    private let phase = Mutex(Phase.idle)

    /// Binds `address` (`127.0.0.1` or `::1`) on `port` (0 = ephemeral) and starts listening.
    init(address: String, port: UInt16, queue: DispatchQueue) throws(SocketError) {
        let ipv6 = address.contains(":")
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw SocketError("socket") }
        do throws(SocketError) {
            try Self.configure(fd, ipv6: ipv6)
            try Self.bind(fd, address: address, port: port, ipv6: ipv6)
            guard listen(fd, 64) == 0 else { throw SocketError("listen") }
            self.port = try Self.boundPort(fd, ipv6: ipv6)
        } catch {
            close(fd)
            throw error
        }
        descriptor = fd
        self.queue = queue
        closed.enter()
    }

    /// Calls `onAccept` with each accepted descriptor; the handler owns it. Does nothing once cancelled.
    func start(onAccept: @escaping @Sendable (Int32) -> Void) {
        let fd = descriptor
        let closed = self.closed
        phase.withLock { phase in
            guard case .idle = phase else { return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler {
                while true {
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { return }
                    onAccept(client)
                }
            }
            source.setCancelHandler {
                close(fd)
                closed.leave()
            }
            source.resume()
            phase = .accepting(source)
        }
    }

    /// Stops accepting and closes the socket (at once if it never started). Safe to call more than once.
    func cancel() {
        let previous = phase.withLock { phase in
            defer { phase = .cancelled }
            return phase
        }
        switch previous {
        case .idle:
            close(descriptor)
            closed.leave()
        case .accepting(let source):
            source.cancel()
        case .cancelled:
            break
        }
    }

    /// Returns once the socket is closed after `cancel()`, so its port can be bound again.
    func waitUntilClosed() async {
        await withCheckedContinuation { continuation in
            closed.notify(queue: queue) { continuation.resume() }
        }
    }

    private static func configure(_ fd: Int32, ipv6: Bool) throws(SocketError) {
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        // Only this address family: never a dual-stack wildcard.
        if ipv6, setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, size) != 0 { throw SocketError("IPV6_V6ONLY") }
        // Lets a restarted server reclaim its port from TIME_WAIT; SO_REUSEPORT (sharing a live
        // port with another process) is deliberately not set.
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, size) == 0 else { throw SocketError("SO_REUSEADDR") }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw SocketError("O_NONBLOCK") }
    }

    private static func bind(_ fd: Int32, address: String, port: UInt16, ipv6: Bool) throws(SocketError) {
        let result: Int32
        if ipv6 {
            var socketAddress = sockaddr_in6()
            socketAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            socketAddress.sin6_family = sa_family_t(AF_INET6)
            socketAddress.sin6_port = port.bigEndian
            guard inet_pton(AF_INET6, address, &socketAddress.sin6_addr) == 1 else {
                throw SocketError("inet_pton", code: EINVAL)
            }
            result = withUnsafePointer(to: &socketAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var socketAddress = sockaddr_in()
            socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            socketAddress.sin_family = sa_family_t(AF_INET)
            socketAddress.sin_port = port.bigEndian
            guard inet_pton(AF_INET, address, &socketAddress.sin_addr) == 1 else {
                throw SocketError("inet_pton", code: EINVAL)
            }
            result = withUnsafePointer(to: &socketAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard result == 0 else { throw SocketError("bind") }
    }

    private static func boundPort(_ fd: Int32, ipv6: Bool) throws(SocketError) -> UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { throw SocketError("getsockname") }
        return withUnsafePointer(to: &storage) { pointer in
            ipv6
                ? pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
                : pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
        }
    }

    /// Whether the peer of a connected socket is a loopback address.
    static func peerIsLoopback(_ fd: Int32) -> Bool {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        guard result == 0 else { return false }
        let family = Int32(storage.ss_family)
        return withUnsafePointer(to: &storage) { pointer in
            switch family {
            case AF_INET:
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr) >> 24 == 127
                }
            case AF_INET6:
                return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    var loopback = in6addr_loopback
                    var address = $0.pointee.sin6_addr
                    return memcmp(&address, &loopback, MemoryLayout<in6_addr>.size) == 0
                }
            default:
                return false
            }
        }
    }
}

/// Asynchronous reads and writes on a connected socket through `DispatchIO`.
final class SocketChannel: Sendable {
    private let channel: DispatchIO
    private let queue: DispatchQueue
    private let closed = Mutex(false)

    /// Takes ownership of `descriptor`; it is closed when the channel closes.
    init(descriptor: Int32, queue: DispatchQueue) {
        var on: Int32 = 1
        // A peer that vanished must fail the write, not kill the process with SIGPIPE.
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        self.queue = queue
        channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in Darwin.close(descriptor) }
        channel.setLimit(lowWater: 1)
    }

    /// Delivers bytes as they arrive; `onEnd` runs once at end of stream, error or close.
    func startReading(onData: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable () -> Void) {
        channel.read(offset: 0, length: Int.max, queue: queue) { done, data, _ in
            if let data, !data.isEmpty { onData(Data(data)) }
            if done { onEnd() }
        }
    }

    /// Writes all of `data`. Returns `false` if the channel is closed or the write fails.
    func write(_ data: Data) async -> Bool {
        guard !closed.withLock({ $0 }) else { return false }
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        return await withCheckedContinuation { continuation in
            channel.write(offset: 0, data: payload, queue: queue) { done, _, error in
                if done { continuation.resume(returning: error == 0) }
            }
        }
    }

    /// Stops pending I/O and closes the socket. Idempotent.
    func close() {
        let first = closed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        if first { channel.close(flags: .stop) }
    }
}
