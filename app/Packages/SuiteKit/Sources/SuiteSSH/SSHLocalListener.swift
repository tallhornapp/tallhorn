import Darwin
import Foundation
import Synchronization

/// A listening socket on `127.0.0.1` that successive tunnels share, one at a time (`SSHTunnelConfiguration.listener`).
///
/// A tunnel that opens its own listener closes it when it stops or fails, and that frees the local port. A client that
/// keeps reconnecting to the port (a database driver, for example) would then reach whichever local process binds it
/// next, and send it what it sends the real server. With a shared listener the port stays taken while a dropped tunnel
/// is replaced: connections that arrive meanwhile wait in the backlog for the next tunnel.
///
/// Close it only after the last tunnel using it has stopped and its client no longer uses the port. Each tunnel
/// accepts on a duplicate of the socket that it closes itself, so a listener closed early stays bound until the
/// tunnels on it have ended, and a tunnel never accepts on another socket that took the closed descriptor's number.
public final class SSHLocalListener: Sendable, Hashable {
    /// The port it listens on.
    public let port: Int
    /// The socket; -1 once closed.
    private let descriptor: Mutex<Int32>

    /// Listens on `127.0.0.1:port`; 0 picks a free port.
    public init(port: Int = 0) throws(SSHError) {
        let fd = try Self.listen(port: port)
        self.port = Self.localPort(of: fd)
        descriptor = Mutex(fd)
    }

    deinit { close() }

    /// The socket, or nil once closed.
    var fileDescriptor: Int32? { descriptor.withLock { $0 >= 0 ? $0 : nil } }

    public var isOpen: Bool { fileDescriptor != nil }

    /// Stops listening (once no tunnel accepts on it any more); connections still waiting in the backlog are reset.
    /// Only the first call does anything.
    public func close() {
        let fd = descriptor.withLock { fd in
            defer { fd = -1 }
            return fd
        }
        if fd >= 0 { Darwin.close(fd) }
    }

    /// A new descriptor for the socket, which the caller closes: what a tunnel accepts on.
    func duplicateDescriptor() throws(SSHError) -> Int32 {
        // Under the lock, so `close()` can't free the number in between.
        let (copy, code) = descriptor.withLock { fd -> (Int32, Int32) in
            guard fd >= 0 else { return (-1, EBADF) }
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            return (copy, copy >= 0 ? 0 : errno)
        }
        guard copy >= 0 else { throw .localListenerFailed(port: port, errno: code) }
        return copy
    }

    public static func == (lhs: SSHLocalListener, rhs: SSHLocalListener) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    /// A non-blocking socket listening on `127.0.0.1:requested` (0: any free port). Loopback only: nothing on the
    /// network can reach a forwarded port. Not inherited by child processes, which could accept on it.
    static func listen(port requested: Int) throws(SSHError) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw .localListenerFailed(port: requested, errno: errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(clamping: requested)).bigEndian
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, SOMAXCONN) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw .localListenerFailed(port: requested, errno: code)
        }
        return fd
    }

    static func localPort(of fd: Int32) -> Int {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
