import Foundation
import SuiteCore

/// How a connection reaches MongoDB through an SSH server (CONN-16, ADR 0016): Bison's built-in client forwards a local
/// port to the connection string's host, as the SSH server sees it.
///
/// Saved with the connection, without secrets: the password and the key's passphrase live in the Keychain (CONN-06),
/// and the key and config files are opened through their bookmarks in `ConnectionProfile.fileBookmarks`.
public struct SSHSettings: Hashable, Sendable, Codable {
    public enum Authentication: String, CaseIterable, Sendable, Codable {
        case password
        /// A private key file, with an optional passphrase.
        case privateKey
    }

    public static let defaultPort = 22

    /// The SSH server, or a `Host` alias from `configFilePath`.
    public var host: String
    /// nil: 22, or the config file's `Port`.
    public var port: Int?
    /// Empty with a config file that names a `User`.
    public var username: String
    public var authentication: Authentication
    /// The private key file (key authentication).
    public var keyFilePath: String?
    /// An OpenSSH client config (`~/.ssh/config`): `host` may be one of its aliases, and its `HostName`, `User` and
    /// `Port` fill in what's left empty here.
    public var configFilePath: String?
    /// The host key the user trusted, for the server it was trusted for. Checked on every connection: a different key
    /// fails closed, and a different server is asked about again.
    public var trustedHostKey: SSHHostKeyRecord?
    /// A trusted key was saved but can't be read back. Connecting then fails closed rather than asking about the
    /// server as if Bison had never connected to it; forgetting the key in the editor is the way out.
    public var hasUnreadableTrustedHostKey = false
    /// While a tunnel is open: the local port it forwards from. Only ever set in memory, never saved.
    public var forwardedPort: Int?

    public init(
        host: String, port: Int? = nil, username: String = "", authentication: Authentication = .password,
        keyFilePath: String? = nil, configFilePath: String? = nil, trustedHostKey: SSHHostKeyRecord? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.keyFilePath = keyFilePath
        self.configFilePath = configFilePath
        self.trustedHostKey = trustedHostKey
    }

    /// The files the tunnel reads, for their bookmarks.
    public var filePaths: [String] { [keyFilePath, configFilePath].compactMap { $0 } }

    /// The server for display: "bastion.example.com" or "bastion.example.com:2222" ("[fe80::1]:2222" for IPv6).
    public var displayServer: String {
        guard let port, port != Self.defaultPort else { return host }
        return SSHForwarding.Target(host: host, port: port).display
    }

    /// Trusts `key` from now on (it replaces any other, an unreadable one included).
    public mutating func trust(_ key: SSHHostKeyRecord) {
        trustedHostKey = key
        hasUnreadableTrustedHostKey = false
    }

    /// Forgets the trusted key, so the next connection asks about the server's key again.
    public mutating func forgetHostKey() {
        trustedHostKey = nil
        hasUnreadableTrustedHostKey = false
    }

    /// The trusted key, when it was trusted for another server or port than `key` came from (the settings changed
    /// since): a question about `key` says so.
    public func previousHostKey(for key: SSHHostKeyRecord) -> SSHHostKeyRecord? {
        trustedHostKey.flatMap { $0.isFor(host: key.host, port: key.port) ? nil : $0 }
    }

    enum CodingKeys: String, CodingKey {
        case host, port, username, authentication, keyFilePath, configFilePath, trustedHostKey
        case unreadableTrustedHostKey
    }

    /// Lenient: whatever can't be read comes back empty rather than losing the settings, so a connection saved with
    /// SSH never connects without it (an incomplete tunnel refuses to open and says what's missing). The trusted key
    /// is the exception: one that can't be read is remembered as such, never as no key (which would ask again).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = (try? container.decode(String.self, forKey: .host)) ?? ""
        port = try? container.decodeIfPresent(Int.self, forKey: .port)
        username = (try? container.decode(String.self, forKey: .username)) ?? ""
        authentication = (try? container.decode(Authentication.self, forKey: .authentication)) ?? .password
        keyFilePath = try? container.decodeIfPresent(String.self, forKey: .keyFilePath)
        configFilePath = try? container.decodeIfPresent(String.self, forKey: .configFilePath)
        let saved = container.contains(.trustedHostKey) && (try? container.decodeNil(forKey: .trustedHostKey)) == false
        trustedHostKey = saved ? try? container.decode(SSHHostKeyRecord.self, forKey: .trustedHostKey) : nil
        let flagged = (try? container.decodeIfPresent(Bool.self, forKey: .unreadableTrustedHostKey)) == true
        hasUnreadableTrustedHostKey = trustedHostKey == nil && (saved || flagged)
    }

    /// Writes what `init(from:)` reads: an unreadable trusted key stays marked as such once saved again.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(host, forKey: .host)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encode(username, forKey: .username)
        try container.encode(authentication, forKey: .authentication)
        try container.encodeIfPresent(keyFilePath, forKey: .keyFilePath)
        try container.encodeIfPresent(configFilePath, forKey: .configFilePath)
        try container.encodeIfPresent(trustedHostKey, forKey: .trustedHostKey)
        if hasUnreadableTrustedHostKey, trustedHostKey == nil {
            try container.encode(true, forKey: .unreadableTrustedHostKey)
        }
    }
}

/// A server host key as Bison shows and remembers it: the server it was trusted for, its type and its SHA-256
/// fingerprint as `ssh-keygen -l` prints it. Not a secret.
public struct SSHHostKeyRecord: Hashable, Sendable, Codable {
    /// The SSH server's host name as connected to (after any config alias), and its port.
    public var host: String
    public var port: Int
    /// The algorithm the key names: `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ssh-rsa`, …
    public var algorithm: String
    /// `SHA256:` and the unpadded base64 digest.
    public var fingerprint: String

    public init(host: String, port: Int, algorithm: String, fingerprint: String) {
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprint = fingerprint
    }

    /// The key type as `ssh-keygen` names it: ED25519, ECDSA, RSA.
    public var keyType: String {
        switch algorithm {
        case "ssh-ed25519": "ED25519"
        case "ssh-ed448": "ED448"
        case "ssh-rsa": "RSA"
        case "ssh-dss": "DSA"
        case let other where other.hasPrefix("ecdsa-sha2-"): "ECDSA"
        default: algorithm
        }
    }

    /// Whether this key was trusted for `host:port`. Host names compare case-insensitively, as in `known_hosts`.
    public func isFor(host: String, port: Int) -> Bool {
        self.port == port && self.host.caseInsensitiveCompare(host) == .orderedSame
    }

    /// The server and port it was trusted for, "host:port", with brackets around an IPv6 address.
    public var display: String { SSHForwarding.Target(host: host, port: port).display }

    /// The server as a question about its key names it: the port only when it isn't 22; an IPv6 address in brackets
    /// either way, so it never reads as a port.
    public var displayServer: String {
        guard port != SSHSettings.defaultPort else { return host.contains(":") ? "[\(host)]" : host }
        return display
    }
}

/// What a running tunnel is doing, for the connection's state (CONN-16).
public enum SSHTunnelStatus: Hashable, Sendable {
    /// Forwarding.
    case up
    /// The SSH connection dropped (`problem`); restarting, this being the `attempt`th try.
    case reconnecting(attempt: Int, problem: Problem)
    /// Gave up: nothing goes through until the connection is opened again.
    case failed(Problem)
}

/// What opening a tunnel needs. Secrets stay in memory only, for as long as the tunnel lives.
public struct SSHTunnelRequest: Sendable {
    public var settings: SSHSettings
    /// The password (password authentication) or the key's passphrase (key authentication), from the Keychain.
    public var secret: String?
    /// Where the SSH server connects each forwarded connection.
    public var target: SSHForwarding.Target
    /// Asked whether to trust a host key no key was trusted for on this server. Never asked about a changed key:
    /// that fails closed.
    public var trust: @Sendable (SSHHostKeyRecord) async -> Bool

    public init(
        settings: SSHSettings, secret: String?, target: SSHForwarding.Target,
        trust: @escaping @Sendable (SSHHostKeyRecord) async -> Bool
    ) {
        self.settings = settings
        self.secret = secret
        self.target = target
        self.trust = trust
    }
}

/// Printed or mirrored (logs, `dump`, a debugger), a request never shows its secret.
extension SSHTunnelRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "SSHTunnelRequest(server: \(settings.displayServer), secret: \(secret == nil ? "none" : "••••"), "
            + "target: \(target.display))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["settings": settings, "target": target], displayStyle: .struct)
    }
}

/// Opens SSH tunnels (CONN-16). The live one runs libssh2 in-process (BisonDriver); tests use a fake.
public protocol SSHTunnelOpener: Sendable {
    /// Connects to the SSH server, checks its host key, signs in and starts forwarding a local port to the target.
    /// `report` hears each step as it starts and ends (Test Connection, CONN-05).
    func open(_ request: SSHTunnelRequest, report: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> any SSHTunnelSession
}

/// One open tunnel. It restarts by itself when the SSH connection drops, on the same local port.
public protocol SSHTunnelSession: AnyObject, Sendable {
    /// The local port (on 127.0.0.1) to connect to: the same for the tunnel's whole life, restarts included.
    var localPort: Int { get }
    /// The host key the server presented when the tunnel opened.
    var hostKey: SSHHostKeyRecord { get }
    /// Starts with the current status; ends once the tunnel has stopped.
    func statusUpdates() -> AsyncStream<SSHTunnelStatus>
    /// Stops forwarding and frees the local port. Close whatever connects through it first.
    ///
    /// Waits until the tunnel has stopped and freed the port, even when the calling task is cancelled; concurrent
    /// calls all wait for the one stop.
    func stop() async
}

/// Where SSH isn't available (the demo catalog, previews): connections that use it fail with an explanation.
public struct UnavailableSSHTunnels: SSHTunnelOpener {
    public init() {}

    public func open(_ request: SSHTunnelRequest, report: @escaping @Sendable (ConnectionTestStep) -> Void)
        async throws -> any SSHTunnelSession
    {
        let problem = Problem(
            title: String(
                localized: "sshSettings.tunnelsUnavailable", defaultValue: "SSH tunnels aren't available here"),
            message: String(
                localized: "sshSettings.tunnelsUnavailableMessage",
                defaultValue: "This window can't open SSH tunnels, so the connection can't be opened."))
        // Test Connection says so at its first step rather than ending with nothing to show.
        report(ConnectionTestStep(.sshServer, .failed(problem)))
        ConnectionTestStep.notReached(after: .sshServer).forEach(report)
        throw problem
    }
}

/// How a connection string goes through a tunnel (CONN-16): one host, as the SSH server sees it, reached at
/// `127.0.0.1:<local port>`.
///
/// A replica set can't be discovered through one forwarded port (its members announce names only the SSH server can
/// reach), so Bison connects directly to the first host. DNS seed lists and socket files can't be forwarded at all.
public enum SSHForwarding {
    public struct Target: Hashable, Sendable {
        public var host: String
        public var port: Int

        public init(host: String, port: Int) {
            self.host = host
            self.port = port
        }

        /// "host:port", with brackets around an IPv6 address.
        public var display: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    }

    static let defaultMongoPort = 27017

    /// Why `uri` can't go through an SSH tunnel, or nil.
    public static func refusal(for uri: MongoURI) -> Problem? {
        if uri.isSRV {
            return Problem(
                title: String(
                    localized: "sshSettings.srvNotThroughSSH",
                    defaultValue: "A DNS seed list (mongodb+srv) can't go through an SSH tunnel"),
                message: String(
                    localized: "sshSettings.srvNotThroughSSHMessage",
                    defaultValue:
                        "Its hosts are looked up on this Mac, but a tunnel needs a host the SSH server can reach."),
                recoverySuggestion: String(
                    localized: "sshSettings.useOneHost",
                    defaultValue: "Turn off DNS seed list and enter the host as the SSH server sees it."))
        }
        if uri.hosts.first?.name.hasSuffix(".sock") == true {
            return Problem(
                title: String(
                    localized: "sshSettings.socketNotThroughSSH",
                    defaultValue: "A socket file can't go through an SSH tunnel"),
                message: String(
                    localized: "sshSettings.socketNotThroughSSHMessage",
                    defaultValue: "SSH forwards to a host name and port."),
                recoverySuggestion: String(
                    localized: "sshSettings.useHostAndPort",
                    defaultValue: "Enter the host and port MongoDB listens on, as the SSH server sees them."))
        }
        return nil
    }

    /// The MongoDB host a tunnel forwards to: the connection string's first host (port 27017 when it has none).
    public static func target(of uri: MongoURI) throws(Problem) -> Target {
        if let refusal = refusal(for: uri) { throw refusal }
        guard let first = uri.hosts.first else {
            throw Problem(
                title: String(localized: "sshSettings.noHost", defaultValue: "The connection string has no host"),
                message: String(
                    localized: "sshSettings.noHostMessage",
                    defaultValue: "The SSH tunnel needs the MongoDB host to forward to."))
        }
        return Target(host: first.name, port: first.port ?? defaultMongoPort)
    }

    public static func target(of uri: String) throws(Problem) -> Target {
        let parsed: MongoURI
        do {
            parsed = try MongoURI(parsing: uri)
        } catch {
            throw Problem(
                title: String(
                    localized: "sshSettings.invalidConnectionString",
                    defaultValue: "The connection string isn't valid"),
                message: error.message)
        }
        return try target(of: parsed)
    }

    /// The connection string to use through a tunnel listening on `127.0.0.1:localPort`: that one host, connected to
    /// directly (`directConnection=true`, without `replicaSet`); a load-balanced deployment keeps `loadBalanced`
    /// instead, which already connects to one host.
    public static func tunneledURI(_ uri: String, localPort: Int) throws(Problem) -> String {
        var parsed: MongoURI
        do {
            parsed = try MongoURI(parsing: uri)
        } catch {
            throw Problem(
                title: String(
                    localized: "sshSettings.invalidConnectionString",
                    defaultValue: "The connection string isn't valid"),
                message: error.message)
        }
        _ = try target(of: parsed)
        parsed.hosts = [MongoURI.Host("127.0.0.1", port: localPort)]
        parsed.replicaSet = nil
        let loadBalanced = parsed.option("loadBalanced").flatMap(MongoURI.libmongocBool) == true
        parsed.directConnection = loadBalanced ? nil : true
        return parsed.string
    }

    /// What to know before connecting through SSH, or nil: with several hosts, only the first is used.
    public static func note(for uri: MongoURI) -> String? {
        guard refusal(for: uri) == nil, uri.hosts.count > 1, let first = try? target(of: uri) else { return nil }
        return String(
            localized: "sshSettings.firstHostOnly",
            defaultValue:
                "Through SSH, Tallhorn connects directly to \(first.display), the first host: other members of a replica set aren't used. Put the host you want first."
        )
    }

    /// Whether TLS through the tunnel would check the server's certificate against 127.0.0.1, which the certificate
    /// almost never names.
    public static func tlsChecksTunnelAddress(_ uri: MongoURI) -> Bool {
        guard uri.usesTLS, !uri.tlsAllowInvalidHostnames else { return false }
        return uri.option("tlsInsecure").flatMap(MongoURI.libmongocBool) != true
    }
}

extension ConnectionProfile {
    /// The host shown for the deployment: the MongoDB host, and the SSH server it's reached through.
    public var displayHostWithTunnel: String {
        guard let ssh, !ssh.host.isEmpty else { return displayHost }
        return String(
            localized: "sshSettings.hostThroughSSH", defaultValue: "\(displayHost) through \(ssh.displayServer)")
    }
}
