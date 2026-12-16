import CryptoKit
import Foundation

/// A server host key as presented during the SSH handshake.
public struct SSHHostKey: Sendable, Hashable {
    /// The key's wire-format blob (RFC 4253 §6.6), as found base64-encoded in `known_hosts`.
    public let blob: Data

    public init(blob: Data) {
        self.blob = blob
    }

    /// The key algorithm named inside the blob, e.g. `ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-nistp256`.
    public var algorithm: String { Self.algorithm(ofBlob: blob) ?? "unknown" }

    /// The OpenSSH-style fingerprint: `SHA256:` + unpadded base64 of the blob's SHA-256.
    public var fingerprint: String { Self.fingerprint(ofBlob: blob) }

    /// `SHA256:<base64 without padding>`, identical to what `ssh-keygen -lf` and `ssh` print.
    public static func fingerprint(ofBlob blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// The first length-prefixed string in the blob, if it is well formed.
    static func algorithm(ofBlob blob: Data) -> String? {
        let bytes = [UInt8](blob)
        guard bytes.count >= 4 else { return nil }
        let length = bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= bytes.count - 4 else { return nil }
        return String(bytes: bytes[4..<(4 + length)], encoding: .utf8)
    }

    /// Whether `fingerprint` names this key. Tolerates a missing `SHA256:` prefix and base64 padding, which people
    /// often paste; comparison of the digest itself is exact (base64 is case-sensitive).
    public func matches(fingerprint expected: String) -> Bool {
        Self.normalized(expected) == Self.normalized(fingerprint)
    }

    static func normalized(_ fingerprint: String) -> String {
        var value = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("sha256:") { value = String(value.dropFirst("sha256:".count)) }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
