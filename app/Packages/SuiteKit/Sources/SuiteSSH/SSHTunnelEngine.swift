import CSSH2
import Darwin
import Foundation
import Synchronization
import os

/// `libssh2_init` must run once per process before any session exists (it also initializes OpenSSL, which is
/// idempotent and shared with the other C libraries). Swift runs a static initializer exactly once, thread-safely.
enum LibSSH2 {
    static let isInitialized: Bool = libssh2_init(0) == 0
}

/// Cross-thread control of the engine: a stop flag and the write end of the self-pipe that wakes its `poll`.
private final class EngineControl: Sendable {
    private struct State {
        var stopRequested = false
        var wakeFD: Int32
    }

    private let state: Mutex<State>

    init(wakeFD: Int32) {
        state = Mutex(State(wakeFD: wakeFD))
    }

    var isStopRequested: Bool { state.withLock { $0.stopRequested } }

    func requestStop() {
        state.withLock { state in
            state.stopRequested = true
            guard state.wakeFD >= 0 else { return }
            var byte: UInt8 = 1
            _ = Darwin.write(state.wakeFD, &byte, 1)  // non-blocking; a full pipe already means "wake up"
        }
    }

    /// Closes the write end under the lock, so `requestStop` can never write to a closed (or reused) descriptor.
    func closeWakeFD() {
        state.withLock { state in
            if state.wakeFD >= 0 { Darwin.close(state.wakeFD) }
            state.wakeFD = -1
        }
    }
}

/// Answer slot for an async host-key verifier awaited by the (synchronous) engine thread.
private final class VerifierAnswer: Sendable {
    let value = Mutex<Bool?>(nil)
    let ready = DispatchSemaphore(value: 0)
}

/// One accepted local connection and its SSH channel.
struct Forward {
    let fd: Int32
    let sourcePort: Int32
    var channel: OpaquePointer?
    var toChannel = ByteBuffer(capacity: SSHTunnelEngine.bufferSize)
    var toClient = ByteBuffer(capacity: SSHTunnelEngine.bufferSize)
    var clientEOF = false  // the local client half-closed
    var eofSent = false  // we forwarded that EOF to the channel
    var channelEOF = false  // the remote end half-closed
    var clientShutDown = false  // we forwarded that EOF to the client
    var failed = false

    var isFinished: Bool {
        failed || (clientEOF && eofSent && toChannel.isEmpty && channelEOF && toClient.isEmpty)
    }
}

/// A libssh2 call that left a packet half-sent: its last send went out only in part. libssh2 keeps that packet in the
/// session's one output buffer and answers every other packet with EAGAIN until the same call is made again with the
/// same arguments. Some packets (EOF, keep-alives, replies to the server's requests) live on libssh2's own stack, so
/// the repeat must also come through the same code path. Until it completes, nothing else calls into libssh2.
enum PendingCall: Equatable {
    case open(fd: Int32)
    case write(fd: Int32)
    case sendEOF(fd: Int32)
    case read(fd: Int32)
    case free(OpaquePointer)
    case keepAlive

    /// The forward the call belongs to.
    var fd: Int32? {
        switch self {
        case .open(let fd), .write(let fd), .sendEOF(let fd), .read(let fd): fd
        case .free, .keepAlive: nil
        }
    }
}

/// Which call owns libssh2's half-sent packet (see `PendingCall`), and a watchdog for repeats that can't finish it.
struct HalfSentCall {
    private(set) var call: PendingCall?
    /// When the call's repeats began to find room on the socket yet send nothing.
    private var stalledSince: Duration?

    /// Whether `call` may run now: it's the half-sent call being repeated, or nothing is half-sent and it's due.
    func mayCall(_ call: PendingCall, due: Bool) -> Bool {
        self.call == call || (self.call == nil && due)
    }

    /// After `call` returned, whatever it returned. While its last send left part of a packet queued, it's the only
    /// call that may run. Once a repeat finishes the packet, the call is done even if it then reports EAGAIN because
    /// it waits to read (a read whose window adjustment went out, an open waiting for its answer): kept pending, it
    /// would hold back every other connection until that data arrived, which can be never.
    mutating func noteReturned(_ call: PendingCall, packetHalfSent: Bool) {
        if packetHalfSent {
            self.call = call
        } else if self.call == call {
            self.call = nil
        }
    }

    /// After one pass of the forward loop: `repeated` was half-sent when the pass began, when the socket `hadRoom`. If
    /// it's still half-sent and libssh2 sent nothing, the repeat didn't reach its packet. That happens when the packet
    /// belongs to another code path, a reply libssh2 half-sent from its stack while reading for another call, which
    /// no repeat can finish.
    mutating func notePass(repeated: PendingCall?, hadRoom: Bool, sentAnything: Bool, now: Duration) {
        guard let repeated, repeated == call, hadRoom, !sentAnything else {
            stalledSince = nil
            return
        }
        if stalledSince == nil { stalledSince = now }
    }

    /// Whether the half-sent call has made no progress, with room on the socket, for `grace`.
    func hasStalled(now: Duration, grace: Duration) -> Bool {
        stalledSince.map { now - $0 >= grace } ?? false
    }
}

/// One address `getaddrinfo` returned for the SSH host.
struct SocketAddress {
    var family: Int32
    var type: Int32
    var proto: Int32
    var storage = sockaddr_storage()
    var length: socklen_t

    init(_ info: addrinfo) {
        family = info.ai_family
        type = info.ai_socktype
        proto = info.ai_protocol
        length = min(info.ai_addrlen, socklen_t(MemoryLayout<sockaddr_storage>.size))
        let count = Int(length)
        withUnsafeMutableBytes(of: &storage) { target in
            if let source = info.ai_addr {
                target.copyMemory(from: UnsafeRawBufferPointer(start: source, count: count))
            }
        }
    }
}

/// Runs one SSH session on one dedicated thread: connect, verify, authenticate, then a `poll` loop that forwards
/// every accepted local connection through its own `direct-tcpip` channel.
///
/// libssh2 sessions are not thread-safe, so every libssh2 call and every socket below happens on that thread.
/// The session runs non-blocking; each wait is a `poll` that also watches a self-pipe, so `stop()` interrupts any
/// phase (except a DNS lookup in progress) promptly.
final class SSHTunnelEngine: @unchecked Sendable {
    // @unchecked Sendable: the thread that runs `run()` is the only one touching the `var`s below; other threads use
    // only the immutable `configuration`, `broadcaster` (itself Sendable) and `control` (Mutex-guarded).
    static let bufferSize = 64 * 1024
    private static let logger = Logger(subsystem: "com.suite.ssh", category: "tunnel")

    let configuration: SSHTunnelConfiguration
    let broadcaster: SSHStateBroadcaster
    private let control: EngineControl
    private let wakeReadFD: Int32

    private var socketFD: Int32 = -1
    private var session: OpaquePointer?
    /// The engine's own descriptor for the listening socket, closed when it ends; for a shared listener, a duplicate.
    private var listenerFD: Int32 = -1
    /// The address it listens on, which this process's clients connect to.
    private var listenerEndpoint = TCPEndpoint(address: 0, port: 0)
    private var forwards: [Forward] = []
    private var pendingOpen: [Int32] = []  // client fds waiting for a channel, oldest first
    /// When (`uptime`) the channel open at the head of `pendingOpen` started; one that never completes would block
    /// every later connection and the keep-alives, so it gets `connectTimeout`.
    private var headOpenStarted: (fd: Int32, at: Duration)?
    private var closingChannels: [OpaquePointer] = []
    /// The libssh2 call that must be repeated before any other (see `PendingCall`).
    private var halfSent = HalfSentCall()
    /// What libssh2 sent and whether its last send went out whole, kept by `countingSend` inside libssh2's calls (on
    /// this thread): libssh2 sends a packet, or the rest of its half-sent one, in one send each, so `lastSendShort`
    /// says exactly whether a packet is half-sent. (Its "outbound blocked" flag doesn't: a write that finds the
    /// channel's window full overwrites it.)
    fileprivate var bytesSent = 0
    fileprivate var lastSendShort = false
    /// Once a stop is requested only a half-sent call may still run, so libssh2 can close the session cleanly.
    private var isStopping = false
    /// Set when libssh2's sends go nowhere: the server stopped taking them, or the session is being torn down.
    private var sendsDiscarded = false
    private var sessionHasIdleData = false
    /// A kqueue watching the session socket edge-triggered, used while unread data sits on it: unlike `poll`, it
    /// reports the server's FIN (`EV_EOF`) even when bytes are still queued ahead of it.
    private var eofWatchFD: Int32 = -1
    /// The password handed to the keyboard-interactive callback, only while that call runs.
    var interactivePassword: String?

    init(configuration: SSHTunnelConfiguration, broadcaster: SSHStateBroadcaster) {
        self.configuration = configuration
        self.broadcaster = broadcaster
        var fds: [Int32] = [-1, -1]
        if pipe(&fds) == 0 {
            for fd in fds { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        }
        wakeReadFD = fds[0]
        control = EngineControl(wakeFD: fds[1])
    }

    /// Whether `run()` owns the pipe (it closes both ends when it finishes).
    private let launched = Mutex(false)

    deinit {
        // Never launched (stopped or dropped before starting): nothing else will close the pipe.
        guard !launched.withLock({ $0 }) else { return }
        control.closeWakeFD()
        if wakeReadFD >= 0 { Darwin.close(wakeReadFD) }
    }

    /// Starts the engine thread. Call once.
    func launch() {
        launched.withLock { $0 = true }
        let thread = Thread { self.run() }
        thread.name = "com.suite.ssh.tunnel"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func requestStop() {
        control.requestStop()
    }

    // MARK: - Lifecycle (engine thread)

    private func run() {
        defer {
            // Write end first, under the control's lock: once it's closed no other thread can write, so closing the
            // read end can't leave a writer facing a pipe with no reader (SIGPIPE would kill the process).
            control.closeWakeFD()
            if wakeReadFD >= 0 { Darwin.close(wakeReadFD) }
        }
        guard broadcaster.update(.connecting) else { return }
        let outcome: SSHError?
        do {
            let hostKey = try connect()
            broadcaster.update(.authenticating(hostKey: hostKey))
            try authenticate()
            let port = try listen()
            if let interval = configuration.keepAliveInterval, let session {
                libssh2_keepalive_config(session, 0, UInt32(max(1, interval.components.seconds)))
            }
            watchSessionForEOF()
            broadcaster.update(.ready(localPort: port, hostKey: hostKey))
            outcome = forwardLoop()
        } catch {
            outcome = error
        }
        tearDown()
        if let outcome, outcome != .cancelled {
            Self.logger.error("SSH tunnel failed: \(String(describing: outcome), privacy: .private)")
            broadcaster.update(.failed(outcome))
        } else {
            broadcaster.update(.closed)
        }
    }

    private var host: String { configuration.host }

    private func deadline() -> ContinuousClock.Instant { .now + configuration.connectTimeout }

    // MARK: - Connect

    private func connect() throws(SSHError) -> SSHHostKey {
        guard wakeReadFD >= 0 else { throw .unexpected(code: errno, detail: "pipe() failed") }
        guard LibSSH2.isInitialized else { throw .unexpected(code: -1, detail: "libssh2_init failed") }
        let deadline = deadline()
        socketFD = try openSocket(until: deadline)
        guard let session = libssh2_session_init_ex(nil, nil, nil, Unmanaged.passUnretained(self).toOpaque()) else {
            throw .unexpected(code: LIBSSH2_ERROR_ALLOC, detail: "libssh2_session_init_ex failed")
        }
        self.session = session
        let send: SendHook = countingSend
        _ = libssh2_session_callback_set2(
            session, LIBSSH2_CALLBACK_SEND, unsafeBitCast(send, to: (@convention(c) () -> Void).self))
        try Self.restrictAlgorithms(session)
        libssh2_session_set_blocking(session, 0)
        let socket = socketFD
        let status = try retry(until: deadline) { libssh2_session_handshake(session, socket) }
        guard status == 0 else { throw lastError(.handshake) }

        var length = 0
        var type: Int32 = 0
        guard let raw = libssh2_session_hostkey(session, &length, &type), length > 0 else {
            throw .handshakeFailed(detail: "the server sent no host key")
        }
        let hostKey = SSHHostKey(blob: Data(bytes: raw, count: length))
        try verify(hostKey)
        return hostKey
    }

    /// Modern algorithms only, in preference order. libssh2 also compiles in SHA-1 key exchange, `ssh-rsa`
    /// (SHA-1) signatures, CBC/RC4/3DES ciphers and MD5/RIPEMD MACs; a server that offers nothing better fails the
    /// handshake instead of getting a weak session silently.
    static let algorithmPreferences: [(method: Int32, list: String)] = [
        (
            LIBSSH2_METHOD_KEX,
            "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,"
                + "ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,"
                + "diffie-hellman-group18-sha512,diffie-hellman-group14-sha256"
        ),
        (
            LIBSSH2_METHOD_HOSTKEY,
            "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256"
        ),
        (LIBSSH2_METHOD_CRYPT_CS, modernCiphers), (LIBSSH2_METHOD_CRYPT_SC, modernCiphers),
        (LIBSSH2_METHOD_MAC_CS, modernMACs), (LIBSSH2_METHOD_MAC_SC, modernMACs),
    ]
    static let modernCiphers =
        "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr"
    static let modernMACs = "hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,hmac-sha2-256,hmac-sha2-512"

    private static func restrictAlgorithms(_ session: OpaquePointer) throws(SSHError) {
        for preference in algorithmPreferences
        where libssh2_session_method_pref(session, preference.method, preference.list) != 0 {
            throw .unexpected(code: preference.method, detail: "libssh2 rejected the algorithm list")
        }
    }

    private func openSocket(until deadline: ContinuousClock.Instant) throws(SSHError) -> Int32 {
        try connect(to: try Self.resolve(host: host, port: configuration.port), until: deadline)
    }

    /// The host's addresses, in the resolver's order.
    static func resolve(host: String, port: Int) throws(SSHError) -> [SocketAddress] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &list)
        guard status == 0, let list else { throw SSHError.resolveFailure(status: status, host: host) }
        defer { freeaddrinfo(list) }
        var addresses: [SocketAddress] = []
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let info = entry {
            addresses.append(SocketAddress(info.pointee))
            entry = info.pointee.ai_next
        }
        return addresses
    }

    /// Connects to the first of `addresses` that answers. Each gets an equal share of the time left, so an address
    /// that silently drops packets (IPv6 on some networks) can't use up the whole deadline before the next is tried.
    func connect(to addresses: [SocketAddress], until deadline: ContinuousClock.Instant) throws(SSHError) -> Int32 {
        var lastErrno = EHOSTUNREACH
        for (index, address) in addresses.enumerated() {
            let fd = socket(address.family, address.type, address.proto)
            guard fd >= 0 else {
                lastErrno = errno
                continue
            }
            Self.configure(socket: fd)
            var target = address
            let length = address.length
            let status = withUnsafePointer(to: &target.storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
            }
            if status == 0 { return Self.watchingForDeadPeer(fd, keepAlive: configuration.keepAliveInterval) }
            guard errno == EINPROGRESS else {
                lastErrno = errno
                Darwin.close(fd)
                continue
            }
            let share = (deadline - .now) / (addresses.count - index)
            do {
                try wait(for: fd, events: Int16(POLLOUT), until: min(deadline, .now + share))
            } catch {
                Darwin.close(fd)
                guard case .timedOut = error else { throw error }
                lastErrno = ETIMEDOUT
                continue
            }
            var soError: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &size)
            if soError == 0 { return Self.watchingForDeadPeer(fd, keepAlive: configuration.keepAliveInterval) }
            lastErrno = soError
            Darwin.close(fd)
        }
        throw SSHError.connectFailure(errno: lastErrno, host: host, port: configuration.port)
    }

    /// Non-blocking, no SIGPIPE, no Nagle (MongoDB wire traffic is request/response).
    private static func configure(socket fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// How TCP notices a server that vanished without closing the connection (a dropped network, a VPN that went
    /// away): keep-alive probes once the connection is idle, and a limit on how long sent data (the SSH keep-alives
    /// included) may go unacknowledged before the connection is dropped. SSH keep-alives alone can't tell: libssh2
    /// doesn't ask for or wait on replies.
    static func deadPeerSettings(keepAlive: Duration?) -> (
        idle: Int32, interval: Int32, probes: Int32, dropAfter: Int32
    ) {
        let idle = max(1, Int32(clamping: (keepAlive ?? .seconds(60)).components.seconds))
        return (idle, 5, 3, max(30, idle * 3))
    }

    static func watchingForDeadPeer(_ fd: Int32, keepAlive: Duration?) -> Int32 {
        let settings = deadPeerSettings(keepAlive: keepAlive)
        func set(_ level: Int32, _ option: Int32, _ value: Int32) {
            var value = value
            setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        set(SOL_SOCKET, SO_KEEPALIVE, 1)
        set(IPPROTO_TCP, TCP_KEEPALIVE, settings.idle)
        set(IPPROTO_TCP, TCP_KEEPINTVL, settings.interval)
        set(IPPROTO_TCP, TCP_KEEPCNT, settings.probes)
        set(IPPROTO_TCP, TCP_RXT_CONNDROPTIME, settings.dropAfter)
        return fd
    }

    private func verify(_ hostKey: SSHHostKey) throws(SSHError) {
        switch configuration.hostKeyPolicy {
        case .trustOnFirstUse:
            return
        case .requireFingerprint(let expected):
            guard hostKey.matches(fingerprint: expected) else {
                throw .hostKeyMismatch(expected: expected, actual: hostKey)
            }
        case .verify(let verifier, let previous):
            if let previous {
                guard hostKey.matches(fingerprint: previous) else {
                    throw .hostKeyMismatch(expected: previous, actual: hostKey)
                }
                return
            }
            let answer = VerifierAnswer()
            let decision = Task {
                let accepted = await verifier.decide(hostKey)
                answer.value.withLock { $0 = accepted }
                answer.ready.signal()
            }
            while answer.ready.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                if control.isStopRequested {
                    decision.cancel()  // so a trust prompt doesn't outlive its tunnel
                    throw .cancelled
                }
            }
            guard answer.value.withLock({ $0 }) == true else { throw .hostKeyRejected(hostKey) }
        }
    }

    // MARK: - Authenticate

    private func authenticate() throws(SSHError) {
        guard let session else { throw .cancelled }
        let deadline = deadline()
        let username = configuration.username
        let userLength = UInt32(username.utf8.count)
        let list = try retryPointer(until: deadline) {
            libssh2_userauth_list(session, username, userLength)
        }
        if list == nil {
            if libssh2_userauth_authenticated(session) != 0 { return }  // "none" was accepted
            throw lastError(.authentication(username: username))
        }
        let offered = list.map { String(cString: $0) }?.split(separator: ",").map(String.init) ?? []

        let status: Int32
        switch configuration.authentication {
        case .password(let password):
            if offered.contains("password") {
                let passwordLength = UInt32(password.utf8.count)
                status = try retry(until: deadline) {
                    libssh2_userauth_password_ex(session, username, userLength, password, passwordLength, nil)
                }
            } else if offered.contains("keyboard-interactive") {
                interactivePassword = password
                defer { interactivePassword = nil }
                status = try retry(until: deadline) {
                    libssh2_userauth_keyboard_interactive_ex(
                        session, username, userLength, keyboardInteractiveResponder)
                }
            } else {
                throw .authenticationMethodUnavailable(offered: offered)
            }
        case .privateKey(let key, let passphrase):
            guard offered.contains("publickey") else { throw .authenticationMethodUnavailable(offered: offered) }
            let pem = try Self.load(key)
            status = try retry(until: deadline) {
                pem.withUnsafeBytes { raw in
                    libssh2_userauth_publickey_frommemory(
                        session, username, Int(userLength), nil, 0,
                        raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count, passphrase)
                }
            }
        }
        guard status == 0 else { throw lastError(.authentication(username: username)) }
    }

    static let maxPrivateKeyBytes = 64 * 1024
    static let maxConnections = 256

    static func load(_ key: SSHPrivateKey) throws(SSHError) -> Data {
        switch key {
        case .contents(let data):
            return data
        case .file(let url):
            // A key is a few KB: refuse anything else (a device, a FIFO, a huge file) before reading it, and keep
            // the path out of the message, which can end up in error details.
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else {
                throw .privateKeyUnreadable(detail: "The key isn't a regular file.")
            }
            guard (values?.fileSize ?? 0) <= maxPrivateKeyBytes else {
                throw .privateKeyUnreadable(detail: "The file is too large to be a private key.")
            }
            do {
                return try Data(contentsOf: url)
            } catch {
                throw .privateKeyUnreadable(detail: "The key file couldn't be read.")
            }
        }
    }

    // MARK: - Listen

    private func listen() throws(SSHError) -> Int {
        // A shared listener's own descriptor may be closed, and its number reused by another socket, while this
        // engine still polls: it accepts on a duplicate of its own instead, which keeps the socket bound until then.
        if let shared = configuration.listener {
            listenerFD = try shared.duplicateDescriptor()
        } else {
            listenerFD = try SSHLocalListener.listen(port: configuration.localPort)
        }
        listenerEndpoint = TCPEndpoint(boundTo: listenerFD)
        return Int(listenerEndpoint.port)
    }

    // MARK: - Forwarding

    /// How long a stop waits for a half-sent packet to go out before it's dropped.
    static let stopGrace: Duration = .seconds(1)
    /// How long the half-sent call may be repeated with room on the socket and nothing sent before the session is
    /// given up as lost (see `HalfSentCall.notePass`).
    static let stallGrace: Duration = .seconds(1)

    /// Runs until stopped (returns `nil`) or the session dies (returns why). Every libssh2 call of the forwarding
    /// phase is made from this loop through `pump(_:)` and `sendKeepAlive(_:)`, each called from one place, with no
    /// value whose size is known only at run time in between: a packet libssh2 half-sent from its own stack can be
    /// finished only by repeating its call at the same stack depth.
    private func forwardLoop() -> SSHError? {
        guard let session else { return .cancelled }
        var failure: SSHError?
        var stopDeadline: Duration?
        while true {
            if !isStopping, control.isStopRequested {
                isStopping = true
                stopDeadline = Self.uptime() + Self.stopGrace
            }
            if isStopping {
                // Stopping, as asked or after a failure: only a half-sent call still runs, so libssh2 can close the
                // channels and free the session. When the server won't take the rest of the packet (it's gone, or the
                // stop's grace period ran out), libssh2's sends go nowhere and the call is repeated once more, which
                // completes the packet. (Not a keep-alive's, unless the next one is due: libssh2 repeats it only
                // then. That's why keep-alives go out only with room for the whole packet.)
                if halfSent.call == nil || sendsDiscarded { break }
                if failure != nil || Self.uptime() >= stopDeadline ?? .zero { discardSends(session) }
            }
            let repeated = halfSent.call
            let hadRoom = repeated != nil && Self.isWritable(socketFD)
            let sentBefore = bytesSent
            var outcome = pump(session)
            var secondsToNext: Int32 = 1
            if case .success = outcome, configuration.keepAliveInterval != nil, !isStopping || repeated == .keepAlive {
                switch sendKeepAlive(session) {
                case .failure(let error): outcome = .failure(error)
                case .success(let seconds): secondsToNext = seconds
                }
            }
            let now = Self.uptime()
            halfSent.notePass(repeated: repeated, hadRoom: hadRoom, sentAnything: bytesSent != sentBefore, now: now)
            if case .success = outcome, !isStopping, halfSent.hasStalled(now: now, grace: allowedStall) {
                outcome = .failure(.connectionLost(detail: "libssh2 is stuck on a packet it can't finish sending"))
            }
            guard failure == nil, case .success(let moved) = outcome else {
                if failure == nil, case .failure(let error) = outcome { failure = error }
                isStopping = true
                continue
            }
            // libssh2 buffers packets for every channel whenever any channel reads, so poll() may sleep only after a
            // pass that moved nothing.
            let timeout = moved ? 0 : pollTimeout(secondsToNextKeepAlive: secondsToNext, stopDeadline: stopDeadline)
            if let error = waitForActivity(timeoutMilliseconds: timeout) {
                failure = error
                isStopping = true
            }
        }
        return failure
    }

    /// How long the half-sent call may go without progress. A keep-alive is repeated only when the next one is due,
    /// which libssh2 counts in whole seconds and from 2 s up.
    private var allowedStall: Duration {
        guard halfSent.call == .keepAlive else { return Self.stallGrace }
        return (configuration.keepAliveInterval ?? .zero) + .seconds(2)
    }

    private func pollTimeout(secondsToNextKeepAlive seconds: Int32, stopDeadline: Duration?) -> Int32 {
        Self.pollTimeout(
            keepAlives: configuration.keepAliveInterval != nil, secondsToNextKeepAlive: seconds,
            everySecond: !pendingOpen.isEmpty || halfSent.call == .keepAlive,
            untilStopDeadline: stopDeadline.map { $0 - Self.uptime() })
    }

    /// How long `poll` may sleep: until the next keep-alive; at most a second while a channel open waits for its
    /// answer (its timeout must be noticed even with keep-alives off) or a keep-alive waits to be repeated; and
    /// never past a stop's grace period.
    static func pollTimeout(
        keepAlives: Bool, secondsToNextKeepAlive seconds: Int32, everySecond: Bool, untilStopDeadline: Duration?
    ) -> Int32 {
        // libssh2 counts from the wall clock: one set back makes the next keep-alive look days away.
        var wait: Int32 = keepAlives ? Int32(clamping: Int64(max(seconds, 1)) * 1000) : -1
        if everySecond { wait = wait < 0 ? 1000 : min(wait, 1000) }
        if let left = untilStopDeadline {
            let milliseconds = Int32(clamping: Self.milliseconds(left) + 1)
            wait = wait < 0 ? milliseconds : min(wait, milliseconds)
        }
        return wait
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds.multipliedReportingOverflow(by: 1000).partialValue + attoseconds / 1_000_000_000_000_000)
    }

    /// Monotonic time since boot, not counting sleep, as a `Duration`: the loop keeps its deadlines without a
    /// `ContinuousClock.Instant`, a type whose size is known only at run time.
    static func uptime() -> Duration {
        .nanoseconds(Int64(clamping: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
    }

    /// After a libssh2 call returned, whatever it returned (see `HalfSentCall.noteReturned`).
    private func noteReturned(_ call: PendingCall) {
        halfSent.noteReturned(call, packetHalfSent: lastSendShort)
    }

    /// One pass over every pending channel open, forward and closing channel. `true` if any bytes or state moved.
    @inline(never)
    private func pump(_ session: OpaquePointer) -> Result<Bool, SSHError> {
        var progressed = false
        if case .failure(let error) = openPendingChannels(session, &progressed) { return .failure(error) }
        for index in forwards.indices {
            if let error = pump(&forwards[index], &progressed) { return .failure(error) }
        }
        retireFinishedForwards(&progressed)
        freeClosingChannels(&progressed)
        return .success(progressed)
    }

    @inline(never)
    private func openPendingChannels(_ session: OpaquePointer, _ progressed: inout Bool) -> Result<Void, SSHError> {
        while let fd = pendingOpen.first, halfSent.mayCall(.open(fd: fd), due: !isStopping) {
            guard let index = forwards.firstIndex(where: { $0.fd == fd }) else {
                pendingOpen.removeFirst()
                continue
            }
            let channel = libssh2_channel_direct_tcpip_ex(
                session, configuration.targetHost, Int32(configuration.targetPort), "127.0.0.1",
                forwards[index].sourcePort)
            noteReturned(.open(fd: fd))
            if let channel {
                forwards[index].channel = channel
                pendingOpen.removeFirst()
                headOpenStarted = nil
                progressed = true
                continue
            }
            let code = libssh2_session_last_errno(session)
            if code == LIBSSH2_ERROR_EAGAIN {
                let now = Self.uptime()
                if headOpenStarted?.fd != fd { headOpenStarted = (fd, now) }
                if let started = headOpenStarted, started.at + configuration.connectTimeout < now {
                    // libssh2 can't abandon an open in progress, so the session is unusable from here on.
                    return .failure(.connectionLost(detail: "The server didn't answer a forwarding request in time."))
                }
                break
            }
            if SSHError.isSessionFatal(code) { return .failure(lastError(.forwarding)) }
            headOpenStarted = nil
            // The server refused this one channel (target unreachable from the server, or forwarding prohibited).
            // Drop the local connection; the client sees a closed socket and the tunnel stays up for the others.
            Self.logger.error(
                "SSH server refused a forwarded connection: \(self.lastErrorMessage(), privacy: .private)")
            forwards[index].failed = true
            pendingOpen.removeFirst()
            progressed = true
        }
        return .success(())
    }

    /// Moves one forward's bytes. Socket reads and writes always run; libssh2 calls only as `halfSent` allows.
    ///
    /// While a write or read on this forward is half-done its buffer stays as it is, so the repeat gets the same
    /// arguments. A write's packet already holds its bytes. A read's repeat must ask for the same length: its
    /// half-sent packet is a window adjustment computed from that length, and libssh2 1.11.1 adds the adjustment it
    /// recomputes from the repeat's length, not the one in the packet, to the window it keeps
    /// (`_libssh2_channel_receive_window_adjust`). Flushing the buffer to the client meanwhile would make the repeat
    /// ask for more, leave libssh2's window larger than the server's for good, and, as the gap grew, stall reads.
    @inline(never)
    private func pump(_ forward: inout Forward, _ progressed: inout Bool) -> SSHError? {
        let fd = forward.fd
        // client → buffer
        if !isStopping, !forward.failed, !forward.clientEOF, forward.toChannel.hasSpace, halfSent.call != .write(fd: fd)
        {
            let count = forward.toChannel.fill { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                progressed = true
            } else if count == 0 {
                forward.clientEOF = true
                progressed = true
            } else if errno != EAGAIN, errno != EINTR {
                forward.failed = true
            }
        }
        if let channel = forward.channel {
            // buffer → channel
            while !forward.toChannel.isEmpty, halfSent.mayCall(.write(fd: fd), due: !isStopping && !forward.failed) {
                let written = forward.toChannel.drain { raw in
                    libssh2_channel_write_ex(
                        channel, 0, raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count)
                }
                noteReturned(.write(fd: fd))
                if written > 0 {
                    progressed = true
                    continue
                }
                if written == Int(LIBSSH2_ERROR_EAGAIN) { break }
                if SSHError.isSessionFatal(Int32(clamping: written)) { return lastError(.forwarding) }
                forward.failed = true
                break
            }
            // client EOF → channel EOF, once everything before it is written, and only with room on the socket for
            // the whole packet, which libssh2 builds on its stack.
            let eofDue =
                !isStopping && !forward.failed && forward.clientEOF && forward.toChannel.isEmpty && !forward.eofSent
            if halfSent.mayCall(.sendEOF(fd: fd), due: eofDue && Self.isWritable(socketFD)) {
                let status = libssh2_channel_send_eof(channel)
                noteReturned(.sendEOF(fd: fd))
                if status != LIBSSH2_ERROR_EAGAIN {
                    if SSHError.isSessionFatal(status) { return lastError(.forwarding) }
                    forward.eofSent = true  // an already-closed channel counts as done
                    progressed = true
                }
            }
            // channel → buffer
            let readDue = !isStopping && !forward.failed && !forward.channelEOF && forward.toClient.hasSpace
            while halfSent.mayCall(.read(fd: fd), due: readDue) {
                let count = forward.toClient.fill { raw in
                    libssh2_channel_read_ex(channel, 0, raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count)
                }
                noteReturned(.read(fd: fd))
                if count > 0 {
                    progressed = true
                    if readDue, forward.toClient.hasSpace { continue }
                    break
                }
                if count == 0 || count == Int(LIBSSH2_ERROR_CHANNEL_CLOSED) {
                    if libssh2_channel_eof(channel) != 0 || count != 0 {
                        forward.channelEOF = true
                        progressed = true
                    }
                } else if count != Int(LIBSSH2_ERROR_EAGAIN) {
                    if SSHError.isSessionFatal(Int32(clamping: count)) { return lastError(.forwarding) }
                    forward.failed = true
                }
                break
            }
        }
        // buffer → client, except while a read is half-done (see above)
        while !forward.toClient.isEmpty, !forward.failed, halfSent.call != .read(fd: fd) {
            let written = forward.toClient.drain { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                progressed = true
                continue
            }
            if written < 0, errno != EAGAIN, errno != EINTR { forward.failed = true }
            break
        }
        if forward.channelEOF, forward.toClient.isEmpty, !forward.clientShutDown, !forward.failed {
            shutdown(fd, SHUT_WR)
            forward.clientShutDown = true
            progressed = true
        }
        return nil
    }

    /// Closes finished forwards. One with a half-sent call, or whose channel is still being opened, stays until that
    /// completes: libssh2 would otherwise finish the call for nobody, or hand the channel to the next connection.
    private func retireFinishedForwards(_ progressed: inout Bool) {
        forwards.removeAll { forward in
            guard forward.isFinished, halfSent.call?.fd != forward.fd, headOpenStarted?.fd != forward.fd else {
                return false
            }
            Darwin.close(forward.fd)
            if let channel = forward.channel { closingChannels.append(channel) }
            pendingOpen.removeAll { $0 == forward.fd }
            progressed = true
            return true
        }
    }

    /// Frees closed channels, each only with room on the socket for its EOF and close packets (libssh2 may build the
    /// EOF on its stack), and each through `freeChannel`: a closure called from inside `removeAll` would reach libssh2
    /// at a different stack depth for the first match than for later ones.
    @inline(never)
    private func freeClosingChannels(_ progressed: inout Bool) {
        var index = 0
        while index < closingChannels.count {
            let channel = closingChannels[index]
            if halfSent.mayCall(.free(channel), due: !isStopping && Self.isWritable(socketFD)), freeChannel(channel) {
                closingChannels.remove(at: index)
                progressed = true
            } else {
                index += 1
            }
        }
    }

    /// Whether libssh2 freed `channel`; false while it's still closing.
    @inline(never)
    private func freeChannel(_ channel: OpaquePointer) -> Bool {
        let status = libssh2_channel_free(channel)
        noteReturned(.free(channel))
        return status != LIBSSH2_ERROR_EAGAIN
    }

    /// Sends a keep-alive when one is due, and only with room on the socket for the whole packet: libssh2 builds it on
    /// its own stack and repeats a half-sent one only when the next is due, so a keep-alive cut short would hold back
    /// every other packet until then. Returns the seconds until the next keep-alive.
    @inline(never)
    private func sendKeepAlive(_ session: OpaquePointer) -> Result<Int32, SSHError> {
        guard halfSent.call == .keepAlive || (halfSent.call == nil && Self.isWritable(socketFD)) else {
            return .success(1)
        }
        var secondsToNext: Int32 = 0
        let status = libssh2_keepalive_send(session, &secondsToNext)
        noteReturned(.keepAlive)
        if status != 0, status != LIBSSH2_ERROR_EAGAIN, SSHError.isSessionFatal(status) {
            return .failure(lastError(.forwarding))
        }
        return .success(secondsToNext)
    }

    static func isWritable(_ fd: Int32) -> Bool {
        var target = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&target, 1, 0) > 0 && target.revents & Int16(POLLOUT) != 0
    }

    /// How many connections one pass takes off the listener: a process connecting without end mustn't keep the loop
    /// from forwarding. The rest wait in the backlog for the next pass.
    static let acceptsPerPass = 64

    private func acceptConnections() {
        for _ in 0..<Self.acceptsPerPass {
            let accepted = Self.acceptNext(on: listenerFD, at: listenerEndpoint, allowing: configuration.allowedClients)
            switch accepted {
            case .nothingWaiting:
                return  // EAGAIN: no more, or a transient error; poll will tell us again
            case .refused:
                continue
            case .connection(let fd, let sourcePort):
                // Each connection holds buffers and a channel; a process opening thousands must not exhaust them.
                guard forwards.count < Self.maxConnections else {
                    Darwin.close(fd)
                    continue
                }
                Self.configure(socket: fd)
                forwards.append(Forward(fd: fd, sourcePort: sourcePort))
                pendingOpen.append(fd)
            }
        }
    }

    /// What taking the next connection off a listener gave.
    enum Accepted: Equatable {
        /// A connection to forward, and the client's port.
        case connection(fd: Int32, sourcePort: Int32)
        /// One that `allowedClients` doesn't allow, already closed.
        case refused
        /// Nothing was waiting (or `accept` failed).
        case nothingWaiting
    }

    /// Takes the next connection waiting on `listener` (which listens on `endpoint`). With `.thisProcess`, another
    /// process's connection is closed at once, before anything is forwarded or kept for it.
    static func acceptNext(on listener: Int32, at endpoint: TCPEndpoint, allowing allowed: SSHAllowedClients)
        -> Accepted
    {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) }
        }
        guard fd >= 0 else { return .nothingWaiting }
        let client = TCPEndpoint(address)
        if allowed == .thisProcess, !LocalPeer.isFromThisProcess(accepted: fd, client: client, listener: endpoint) {
            Darwin.close(fd)
            logger.debug("Closed a connection to the forwarded port from another process")
            return .refused
        }
        return .connection(fd: fd, sourcePort: Int32(client.port))
    }

    /// Blocks in `poll` until a socket, the session or the wake pipe needs attention. Returns an error only when the
    /// session is found dead while idle.
    private func waitForActivity(timeoutMilliseconds: Int32) -> SSHError? {
        // Only ask for session readability when some call will consume it; otherwise a pending packet (for example
        // a server keep-alive) would make `poll` return immediately forever. Nothing reads while a call is half-sent
        // or the tunnel is stopping.
        let canConsume =
            halfSent.call == nil && !isStopping
            && (!pendingOpen.isEmpty || !closingChannels.isEmpty
                || forwards.contains { $0.channel != nil && !$0.channelEOF && $0.toClient.hasSpace })
        if canConsume { sessionHasIdleData = false }
        let watchEOF = sessionHasIdleData && eofWatchFD >= 0
        var sessionEvents: Int16 = 0
        if !watchEOF { sessionEvents |= Int16(POLLIN) }
        // A half-sent keep-alive is repeated only when its next one is due, so waiting for room would spin.
        if lastSendShort, halfSent.call != .keepAlive { sessionEvents |= Int16(POLLOUT) }

        var fds = [
            pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: isStopping ? -1 : listenerFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: socketFD, events: sessionEvents, revents: 0),
            pollfd(fd: watchEOF ? eofWatchFD : -1, events: Int16(POLLIN), revents: 0),
        ]
        for forward in forwards {
            fds.append(Self.pollEntry(for: forward, halfSent: halfSent.call, isStopping: isStopping))
        }
        let ready = poll(&fds, nfds_t(fds.count), timeoutMilliseconds)
        guard ready > 0 else { return nil }  // timeout (keep-alive due) or EINTR
        if fds[0].revents != 0 { drainWakePipe() }
        if fds[1].revents & Int16(POLLIN) != 0 { acceptConnections() }
        let sessionRevents = fds[2].revents
        if sessionRevents & Int16(POLLHUP | POLLERR) != 0 {
            return .connectionLost(detail: "the SSH server closed the connection")
        }
        if fds[3].revents != 0, serverSentEOF() {
            return .connectionLost(detail: "the SSH server closed the connection")
        }
        if !canConsume, sessionRevents & Int16(POLLIN) != 0 {
            var byte: UInt8 = 0
            let peeked = recv(socketFD, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if peeked == 0 || (peeked < 0 && errno != EAGAIN && errno != EINTR) {
                return .connectionLost(detail: "the SSH server closed the connection")
            }
            sessionHasIdleData = peeked > 0
        }
        return nil
    }

    /// What `poll` watches on a forward's socket. A forward whose write or read is half-sent leaves that buffer alone
    /// until it completes. A failed one isn't watched at all: nothing more is read from or written to it, and its
    /// dead socket would report itself ready on every call, spinning the loop until the forward is retired.
    static func pollEntry(for forward: Forward, halfSent: PendingCall?, isStopping: Bool) -> pollfd {
        guard !forward.failed else { return pollfd(fd: -1, events: 0, revents: 0) }
        var events: Int16 = 0
        if !isStopping, !forward.clientEOF, forward.toChannel.hasSpace, halfSent != .write(fd: forward.fd) {
            events |= Int16(POLLIN)
        }
        if !forward.toClient.isEmpty, halfSent != .read(fd: forward.fd) { events |= Int16(POLLOUT) }
        return pollfd(fd: forward.fd, events: events, revents: 0)
    }

    private func watchSessionForEOF() {
        eofWatchFD = kqueue()
        guard eofWatchFD >= 0 else { return }  // fall back to keep-alives noticing a dead server
        // kevent64: the plain `kevent` function is shadowed by the struct of the same name in Swift.
        var change = kevent64_s(
            ident: UInt64(socketFD), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0,
            udata: 0, ext: (0, 0))
        _ = kevent64(eofWatchFD, &change, 1, nil, 0, 0, nil)
    }

    /// Collects pending kqueue events; `true` if the server half-closed the connection.
    private func serverSentEOF() -> Bool {
        var event = kevent64_s()
        var noWait = timespec()
        var sawEOF = false
        while kevent64(eofWatchFD, nil, 0, &event, 1, 0, &noWait) > 0 {
            if event.flags & UInt16(EV_EOF) != 0 { sawEOF = true }
        }
        return sawEOF
    }

    private func drainWakePipe() {
        var buffer = [UInt8](repeating: 0, count: 64)
        while Darwin.read(wakeReadFD, &buffer, buffer.count) > 0 {}
    }

    // MARK: - Teardown

    /// Best-effort goodbye, then free everything. Shutting the socket down first makes libssh2's remaining
    /// channel-close sends fail fast instead of waiting for replies from a server that may be gone.
    private func tearDown() {
        // The engine's own descriptor. A shared listener stays open through its own, so the port stays taken until a
        // replacement tunnel serves it.
        if listenerFD >= 0 { Darwin.close(listenerFD) }
        listenerFD = -1
        for forward in forwards { Darwin.close(forward.fd) }
        forwards.removeAll()
        pendingOpen.removeAll()
        closingChannels.removeAll()  // libssh2_session_free frees every channel the session still has
        if let session {
            // A goodbye the server may still read (the forward loop finished any half-sent packet first).
            let deadline = ContinuousClock.now + .seconds(1)
            var goodbye = sendsDiscarded ? 0 : disconnect(session)
            while goodbye == LIBSSH2_ERROR_EAGAIN, ContinuousClock.now < deadline {
                var fds = pollfd(fd: socketFD, events: Int16(POLLOUT), revents: 0)
                _ = poll(&fds, 1, 100)
                goodbye = disconnect(session)
            }
            if socketFD >= 0 { shutdown(socketFD, SHUT_RDWR) }
            // Nothing reaches the server now, but libssh2 still sends while it closes channels, and a half-sent
            // goodbye would make it refuse those sends forever: let them go nowhere, finish the goodbye, free.
            discardSends(session)
            if goodbye == LIBSSH2_ERROR_EAGAIN { _ = disconnect(session) }
            var status = libssh2_session_free(session)
            var attempts = 0
            while status == LIBSSH2_ERROR_EAGAIN, attempts < 100 {
                attempts += 1
                status = libssh2_session_free(session)
            }
            if status != 0 {
                Self.unfreedSessions.withLock { $0 += 1 }
                Self.logger.error("libssh2 couldn't free an SSH session (error \(status, privacy: .public))")
            }
            self.session = nil
        }
        if eofWatchFD >= 0 { Darwin.close(eofWatchFD) }
        eofWatchFD = -1
        if socketFD >= 0 { Darwin.close(socketFD) }
        socketFD = -1
    }

    /// SSH sessions libssh2 couldn't free (a packet was left half-sent where no call can finish it). Diagnostics.
    static let unfreedSessions = Mutex(0)

    private func disconnect(_ session: OpaquePointer) -> Int32 {
        libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "closed", "")
    }

    /// From now on libssh2's sends report success without sending anything: the server stopped taking them, and the
    /// session only needs to be closed and freed.
    private func discardSends(_ session: OpaquePointer) {
        guard !sendsDiscarded else { return }
        sendsDiscarded = true
        let send: SendHook = discardingSend
        _ = libssh2_session_callback_set2(
            session, LIBSSH2_CALLBACK_SEND, unsafeBitCast(send, to: (@convention(c) () -> Void).self))
    }

    // MARK: - Helpers

    /// Waits until `fd` is ready for `events`, the deadline passes (`timedOut`) or a stop is requested (`cancelled`).
    private func wait(for fd: Int32, events: Int16, until deadline: ContinuousClock.Instant) throws(SSHError) {
        while true {
            if control.isStopRequested { throw .cancelled }
            let remaining = deadline - .now
            guard remaining > .zero else { throw .timedOut(host: host) }
            let milliseconds = Int32(clamping: remaining.components.seconds * 1000 + 1)
            var fds = [
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: fd, events: events, revents: 0),
            ]
            let ready = poll(&fds, 2, min(milliseconds, 60_000))
            if control.isStopRequested { throw .cancelled }
            if ready > 0, fds[1].revents != 0 { return }
        }
    }

    /// Repeats a non-blocking libssh2 call that returns `LIBSSH2_ERROR_EAGAIN` until it finishes.
    private func retry(until deadline: ContinuousClock.Instant, _ operation: () -> Int32) throws(SSHError) -> Int32 {
        while true {
            let status = operation()
            guard status == LIBSSH2_ERROR_EAGAIN else { return status }
            try waitForSession(until: deadline)
        }
    }

    /// Like `retry`, for calls that return `NULL` and set `LIBSSH2_ERROR_EAGAIN` as the session's last error.
    private func retryPointer<T>(
        until deadline: ContinuousClock.Instant, _ operation: () -> UnsafeMutablePointer<T>?
    ) throws(SSHError) -> UnsafeMutablePointer<T>? {
        while true {
            if let result = operation() { return result }
            guard let session, libssh2_session_last_errno(session) == LIBSSH2_ERROR_EAGAIN else { return nil }
            try waitForSession(until: deadline)
        }
    }

    private func waitForSession(until deadline: ContinuousClock.Instant) throws(SSHError) {
        guard let session else { throw .cancelled }
        let directions = libssh2_session_block_directions(session)
        var events: Int16 = 0
        if directions & LIBSSH2_SESSION_BLOCK_INBOUND != 0 { events |= Int16(POLLIN) }
        if directions & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
        try wait(for: socketFD, events: events == 0 ? Int16(POLLIN) : events, until: deadline)
    }

    private func lastErrorMessage() -> String {
        guard let session else { return "" }
        var message: UnsafeMutablePointer<CChar>?
        var length: Int32 = 0
        libssh2_session_last_error(session, &message, &length, 0)
        return message.map { String(cString: $0) } ?? ""
    }

    private func lastError(_ phase: SSHError.Phase) -> SSHError {
        guard let session else { return .cancelled }
        let message = lastErrorMessage()
        return SSHError.libssh2(
            code: libssh2_session_last_errno(session), message: message, phase: phase, host: host)
    }
}

/// Answers every keyboard-interactive prompt with the configured password (PAM's "Password:" prompt). Runs
/// synchronously inside `libssh2_userauth_keyboard_interactive_ex` on the engine thread. libssh2 frees the
/// responses with `free`, so they are allocated with `malloc`.
func keyboardInteractiveResponder(
    name: UnsafePointer<CChar>?, nameLength: Int32, instruction: UnsafePointer<CChar>?, instructionLength: Int32,
    promptCount: Int32, prompts: UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?,
    responses: UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) {
    guard let responses, let context = abstract?.pointee else { return }
    let engine = Unmanaged<SSHTunnelEngine>.fromOpaque(context).takeUnretainedValue()
    // Only a lone hidden prompt ("Password:") gets the password. Anything else (an OTP, a question, several
    // prompts) is left unanswered so authentication fails, rather than sending the password to whatever is asked.
    guard let password = engine.interactivePassword, promptCount == 1, let prompts, prompts[0].echo == 0 else {
        return
    }
    // libssh2 sends `length` bytes of `text`: copy exactly the password's bytes, a NUL inside it included, and never
    // read past them.
    let bytes = Array(password.utf8)
    guard let text = malloc(bytes.count + 1)?.assumingMemoryBound(to: CChar.self) else { return }
    bytes.withUnsafeBytes { raw in
        if let base = raw.baseAddress { memcpy(text, base, raw.count) }
    }
    text[bytes.count] = 0
    responses[0].text = text
    responses[0].length = UInt32(clamping: bytes.count)
}

private typealias SendHook =
    @convention(c) (libssh2_socket_t, UnsafeRawPointer?, Int, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
    -> Int

/// The engine whose session called a send hook (the session's abstract pointer, set when it was created).
private func engine(_ abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> SSHTunnelEngine? {
    abstract?.pointee.map { Unmanaged<SSHTunnelEngine>.fromOpaque($0).takeUnretainedValue() }
}

/// libssh2's own send (`send`; EAGAIN for EINTR and EWOULDBLOCK, otherwise the negated errno) that also tells the
/// engine what went out (see `SSHTunnelEngine.lastSendShort`). libssh2 calls it on the engine's thread.
private func countingSend(
    _ socket: libssh2_socket_t, _ buffer: UnsafeRawPointer?, _ length: Int, _ flags: Int32,
    _ abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int {
    let sent = Darwin.send(socket, buffer, length, flags)
    let code = errno
    if let engine = engine(abstract) {
        engine.bytesSent &+= max(sent, 0)
        engine.lastSendShort = sent != length
    }
    guard sent < 0 else { return sent }
    return code == EINTR || code == EAGAIN ? -Int(EAGAIN) : -Int(code)
}

/// A libssh2 send that reports every byte sent and sends nothing (see `SSHTunnelEngine.discardSends`).
private func discardingSend(
    _ socket: libssh2_socket_t, _ buffer: UnsafeRawPointer?, _ length: Int, _ flags: Int32,
    _ abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int {
    engine(abstract)?.lastSendShort = false
    return length
}
