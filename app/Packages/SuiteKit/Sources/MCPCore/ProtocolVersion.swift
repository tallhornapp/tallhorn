import Foundation

/// The two generations of the MCP protocol the engine serves.
public enum ProtocolEra: Sendable, Hashable {
    /// Initialize-based sessions (2025-06-18, 2025-11-25): `initialize`, then requests in a session.
    case legacy
    /// Stateless requests (2026-07-28): every request names its revision and capabilities in `_meta`.
    case stateless
}

/// An MCP protocol revision, identified by its date string.
public struct ProtocolVersion: RawRepresentable, Sendable, Hashable, Comparable, CustomStringConvertible,
    ExpressibleByStringLiteral
{
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    /// 2025-06-18, the oldest legacy revision served.
    public static let june2025: ProtocolVersion = "2025-06-18"
    /// 2025-11-25, the newest initialize-based revision.
    public static let november2025: ProtocolVersion = "2025-11-25"
    /// 2026-07-28, the stateless revision.
    public static let july2026: ProtocolVersion = "2026-07-28"

    /// Every revision this engine implements, newest first.
    public static let all: [ProtocolVersion] = [.july2026, .november2025, .june2025]

    /// Revisions from 2026-07-28 onwards are stateless. Revision strings are ISO dates, so they
    /// compare correctly as strings.
    public var era: ProtocolEra { self >= .july2026 ? .stateless : .legacy }

    public var description: String { rawValue }

    public static func < (lhs: ProtocolVersion, rhs: ProtocolVersion) -> Bool { lhs.rawValue < rhs.rawValue }
}
