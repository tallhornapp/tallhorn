import CryptoKit
import Foundation
import Synchronization

/// Validates `Authorization: Bearer …` against the configured tokens in constant time.
///
/// Tokens are compared as SHA-256 digests so the comparison takes the same time whatever the
/// token length, and every configured token is checked so timing doesn't reveal which matched.
public final class BearerTokenAuthenticator: Sendable {
    private let digests: Mutex<[(id: String, digest: [UInt8])]>

    /// - Parameter tokens: credential id → token. Ids appear in audit records; tokens never do.
    public init(tokens: [String: String]) {
        digests = Mutex(Self.digest(tokens))
    }

    /// Replaces the tokens (Regenerate). Existing HTTP connections re-check on their next request.
    public func setTokens(_ tokens: [String: String]) {
        let new = Self.digest(tokens)
        digests.withLock { $0 = new }
    }

    /// The credential id the header authenticates, or `nil`.
    public func authenticate(authorizationHeader header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let presented = Array(SHA256.hash(data: Data(parts[1].trimmingCharacters(in: .whitespaces).utf8)))
        var match: String?
        for entry in digests.withLock({ $0 }) where Self.constantTimeEqual(entry.digest, presented) && match == nil {
            match = entry.id
        }
        return match
    }

    /// Compares equal-length byte arrays without an early exit.
    public static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }

    /// A random URL-safe token with 256 bits of entropy.
    public static func generateToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func digest(_ tokens: [String: String]) -> [(id: String, digest: [UInt8])] {
        tokens.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map {
            (id: $0.key, digest: Array(SHA256.hash(data: Data($0.value.utf8))))
        }
    }
}

/// Host and Origin checks that stop DNS rebinding and browser pages from reaching the server.
public enum LoopbackOriginPolicy {
    /// Host names that mean this machine's loopback interface.
    public static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "[::1]"]

    /// `Host` must name a loopback host and exactly the server's port.
    public static func isAllowedHost(_ host: String?, port: UInt16) -> Bool {
        guard let host = host?.lowercased(), let (name, hostPort) = split(authority: host) else { return false }
        return loopbackHosts.contains(name) && hostPort == port
    }

    /// `Origin` must be absent, or an http(s) origin on a loopback host and exactly the server's `port` (an origin
    /// without a port means its scheme's default, 80 or 443). A page served from another local port, by any other
    /// program, is another origin. `null` (sandboxed frames, file URLs) is refused.
    public static func isAllowedOrigin(_ origin: String?, port: UInt16) -> Bool {
        guard let origin = origin?.lowercased() else { return true }
        for (scheme, defaultPort) in [("http://", UInt16(80)), ("https://", UInt16(443))] where origin.hasPrefix(scheme)
        {
            let authority = String(origin.dropFirst(scheme.count))
            guard !authority.contains("/"), !authority.contains("@"),
                let (name, originPort) = split(authority: authority)
            else { return false }
            return loopbackHosts.contains(name) && (originPort ?? defaultPort) == port
        }
        return false
    }

    /// Splits `host[:port]` (with bracketed IPv6). A missing port yields `nil` for the port.
    static func split(authority: String) -> (name: String, port: UInt16?)? {
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let name = String(authority[...close])
            let rest = authority[authority.index(after: close)...]
            if rest.isEmpty { return (name, nil) }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()) else { return nil }
            return (name, port)
        }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1: return (authority, nil)
        case 2:
            guard let port = UInt16(parts[1]) else { return nil }
            return (String(parts[0]), port)
        default: return nil
        }
    }
}
