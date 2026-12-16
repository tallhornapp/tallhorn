import Darwin

/// One end of an IPv4 TCP connection, in host byte order.
struct TCPEndpoint: Hashable, Sendable {
    var address: UInt32
    var port: UInt16

    init(address: UInt32, port: UInt16) {
        self.address = address
        self.port = port
    }

    /// From an address as the kernel fills it in (network byte order).
    init(_ address: sockaddr_in) {
        self.init(address: UInt32(bigEndian: address.sin_addr.s_addr), port: UInt16(bigEndian: address.sin_port))
    }

    /// The address a socket is bound to.
    init(boundTo fd: Int32) {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.init(address)
    }
}

/// A TCP socket of this process, by descriptor, with the two ends of its connection.
struct OwnTCPSocket: Hashable, Sendable {
    var fd: Int32
    var local: TCPEndpoint
    var remote: TCPEndpoint
}

/// Tells this process's connections to a loopback listener from everyone else's (`SSHAllowedClients.thisProcess`).
///
/// The kernel never lets two TCP connections share both ends. So a connection accepted from `client` came from this
/// process exactly when one of this process's own sockets is connected from `client` to the listener. libproc lists
/// a process's sockets with both ends, and a process may always ask about itself, inside the App Sandbox too.
enum LocalPeer {
    /// Whether one of `sockets`, other than the `accepted` one (the server end of the same connection), is connected
    /// from `client` to `listener`.
    static func isOwnConnection(
        client: TCPEndpoint, listener: TCPEndpoint, accepted: Int32, among sockets: [OwnTCPSocket]
    ) -> Bool {
        sockets.contains { $0.fd != accepted && $0.local == client && $0.remote == listener }
    }

    /// Whether the connection accepted as `accepted`, from `client` to `listener`, came from this process.
    static func isFromThisProcess(accepted: Int32, client: TCPEndpoint, listener: TCPEndpoint) -> Bool {
        isOwnConnection(client: client, listener: listener, accepted: accepted, among: ownTCPSockets())
    }

    /// This process's IPv4 TCP sockets. Empty if libproc can't say, so that nothing is let through.
    static func ownTCPSockets() -> [OwnTCPSocket] {
        let pid = getpid()
        return descriptors(of: pid).compactMap { entry in
            guard entry.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return nil }
            return tcpSocket(pid: pid, fd: entry.proc_fd)
        }
    }

    /// Every open descriptor of `pid`, in ascending order; none if libproc fails. The first listing has room for
    /// `capacity` descriptors: by default what libproc asks for, and more for those other threads open meanwhile. One
    /// that fills its buffer may have been cut short, and the one cut off could be the client's: it's taken again with
    /// twice the room.
    static func descriptors(of pid: pid_t, capacity first: Int? = nil) -> [proc_fdinfo] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        var capacity = max(1, first ?? Int(max(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0), 0)) / stride + 64)
        for _ in 0..<4 {
            var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let filled = entries.withUnsafeMutableBytes { buffer in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(clamping: buffer.count))
            }
            let count = Int(max(filled, 0)) / stride
            if count < capacity { return Array(entries.prefix(count)) }
            capacity *= 2
        }
        return []
    }

    private static func tcpSocket(pid: pid_t, fd: Int32) -> OwnTCPSocket? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
            Int(info.psi.soi_kind) == SOCKINFO_TCP
        else { return nil }
        let ends = info.psi.soi_proto.pri_tcp.tcpsi_ini
        guard ends.insi_vflag & UInt8(INI_IPV4) != 0 else { return nil }
        return OwnTCPSocket(
            fd: fd,
            local: TCPEndpoint(
                address: UInt32(bigEndian: ends.insi_laddr.ina_46.i46a_addr4.s_addr), port: port(ends.insi_lport)),
            remote: TCPEndpoint(
                address: UInt32(bigEndian: ends.insi_faddr.ina_46.i46a_addr4.s_addr), port: port(ends.insi_fport)))
    }

    /// libproc's ports are the kernel's 16-bit values in network byte order, held in an `Int32`.
    static func port(_ raw: Int32) -> UInt16 { UInt16(bigEndian: UInt16(truncatingIfNeeded: raw)) }
}
