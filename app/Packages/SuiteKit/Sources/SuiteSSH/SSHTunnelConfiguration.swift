import Foundation

/// Everything needed to open an SSH session and forward one local port to a target behind it.
///
/// Secrets (passwords, passphrases, key material) are held only in memory for as long as the tunnel lives;
/// callers load them from the Keychain and never persist this value.
public struct SSHTunnelConfiguration: Sendable, Hashable {
    /// The SSH server (bastion) to connect to.
    public var host: String
    /// 1…65535.
    public var port: Int { didSet { port = Self.clamped(port: port, lowest: 1) } }
    public var username: String
    public var authentication: SSHAuthentication
    public var hostKeyPolicy: SSHHostKeyPolicy
    /// Where the SSH server should connect each forwarded connection (resolved on the server side).
    public var targetHost: String
    /// 1…65535.
    public var targetPort: Int { didSet { targetPort = Self.clamped(port: targetPort, lowest: 1) } }
    /// The local port to listen on (on 127.0.0.1), 0…65535. 0 picks a free ephemeral port. Unused with `listener`.
    public var localPort: Int { didSet { localPort = Self.clamped(port: localPort, lowest: 0) } }
    /// A listener to accept on instead of opening one. The tunnel leaves it open when it stops or fails, so a
    /// replacement tunnel can take over the same port; its owner closes it (see `SSHLocalListener`).
    public var listener: SSHLocalListener?
    /// Which local processes may use the forwarded port. By default only this one: see `SSHAllowedClients`.
    public var allowedClients: SSHAllowedClients
    /// Upper bound for each phase of connecting: TCP connect + handshake, and authentication. At most an hour.
    public var connectTimeout: Duration { didSet { connectTimeout = Self.clamped(timeout: connectTimeout) } }
    /// How often to send SSH keep-alives while the tunnel is up (1 second to 1 hour), or `nil` to disable them.
    public var keepAliveInterval: Duration? {
        didSet { keepAliveInterval = Self.clamped(keepAlive: keepAliveInterval) }
    }

    public init(
        host: String, port: Int = 22, username: String, authentication: SSHAuthentication,
        hostKeyPolicy: SSHHostKeyPolicy, targetHost: String, targetPort: Int, localPort: Int = 0,
        listener: SSHLocalListener? = nil, allowedClients: SSHAllowedClients = .thisProcess,
        connectTimeout: Duration = .seconds(20), keepAliveInterval: Duration? = .seconds(15)
    ) {
        self.host = host
        self.port = Self.clamped(port: port, lowest: 1)
        self.username = username
        self.authentication = authentication
        self.hostKeyPolicy = hostKeyPolicy
        self.targetHost = targetHost
        self.targetPort = Self.clamped(port: targetPort, lowest: 1)
        self.localPort = Self.clamped(port: localPort, lowest: 0)
        self.listener = listener
        self.allowedClients = allowedClients
        self.connectTimeout = Self.clamped(timeout: connectTimeout)
        self.keepAliveInterval = Self.clamped(keepAlive: keepAliveInterval)
    }

    // Out-of-range values would trap in the engine's integer and time arithmetic, so every way of setting them
    // (the initializer and each property) keeps them to what can work.

    private static func clamped(port: Int, lowest: Int) -> Int { min(max(port, lowest), 65_535) }

    private static func clamped(timeout: Duration) -> Duration { min(max(timeout, .zero), .seconds(3_600)) }

    private static func clamped(keepAlive: Duration?) -> Duration? {
        keepAlive.map { min(max($0, .seconds(1)), .seconds(3_600)) }
    }
}

/// Which local processes may connect to a tunnel's forwarded port, `127.0.0.1:<localPort>`.
///
/// Whatever connects there reaches the target through the user's SSH session, from the SSH server's side of the
/// network: often a database without a password of its own.
public enum SSHAllowedClients: Sendable, Hashable {
    /// Only this process. A connection from any other process, another user's included, is closed as soon as it's
    /// accepted, before anything is forwarded for it.
    case thisProcess
    /// Any process on this Mac, as with `ssh -L`.
    case anyLocalProcess
}

/// How to prove the user's identity to the SSH server. ssh-agent is not available in the App Sandbox.
public enum SSHAuthentication: Sendable, Hashable {
    /// Password authentication; falls back to keyboard-interactive (answering every prompt with the password)
    /// when the server only offers that, as PAM-based servers commonly do.
    case password(String)
    /// Public-key authentication with a private key in OpenSSH or PEM format, optionally encrypted.
    case privateKey(SSHPrivateKey, passphrase: String?)
}

/// Where the private key comes from.
public enum SSHPrivateKey: Sendable, Hashable {
    /// The key file's contents.
    case contents(Data)
    /// A key file on disk. Under the App Sandbox the caller must hold access to it (security-scoped bookmark)
    /// until `SSHTunnel.start()` returns.
    case file(URL)
}

/// How the server's host key is checked before any credentials are sent.
public enum SSHHostKeyPolicy: Sendable, Hashable {
    /// Accept only a host key with this fingerprint (`SHA256:…`, as `ssh-keygen -lf` prints it).
    case requireFingerprint(String)
    /// Accept whatever key the server presents. The key is reported in `SSHTunnelState.ready` so the caller can
    /// remember it and use `requireFingerprint` (or `verify(_:previous:)`) from then on. Only for a host whose key
    /// has never been seen: once one is known, using this again would accept a changed key silently.
    case trustOnFirstUse
    /// Ask the caller (for example, the user in a sheet) whether to trust an unknown key. With `previous` (the
    /// fingerprint trusted before), the same key is accepted without asking and a *different* one fails closed
    /// with `hostKeyMismatch`: a changed key is never just a question.
    case verify(SSHHostKeyVerifier, previous: String? = nil)
}

extension SSHHostKeyPolicy {
    /// Applies the policy to the key a server presented, as `SSHTunnel` does before sending any credentials: returns
    /// when the key is trusted, and throws `hostKeyMismatch` or `hostKeyRejected` when it isn't. For other
    /// `SSHTransport`s (test fakes included), so every transport checks keys the same way.
    public func check(_ key: SSHHostKey) async throws(SSHError) {
        switch self {
        case .trustOnFirstUse:
            return
        case .requireFingerprint(let expected):
            guard key.matches(fingerprint: expected) else { throw .hostKeyMismatch(expected: expected, actual: key) }
        case .verify(let verifier, let previous):
            if let previous {
                guard key.matches(fingerprint: previous) else {
                    throw .hostKeyMismatch(expected: previous, actual: key)
                }
                return
            }
            guard await verifier.decide(key) else { throw .hostKeyRejected(key) }
        }
    }
}

/// An async decision about an unknown or changed host key. Equality is identity, so configurations stay `Hashable`.
public struct SSHHostKeyVerifier: Sendable, Hashable {
    let id = UUID()
    let decide: @Sendable (SSHHostKey) async -> Bool

    public init(_ decide: @escaping @Sendable (SSHHostKey) async -> Bool) {
        self.decide = decide
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// Secrets must never reach logs or errors through string interpolation, `dump` or reflection.
extension SSHAuthentication: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .password: "password(••••)"
        case .privateKey(_, let passphrase): passphrase == nil ? "privateKey" : "privateKey(passphrase: ••••)"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

extension SSHPrivateKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .contents: "contents(••••)"
        case .file: "file"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}
