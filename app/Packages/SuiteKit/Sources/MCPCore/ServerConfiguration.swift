import Foundation
import MCPWire

/// Who may reuse a cached `tools/list` or `server/discover` result (`cacheScope`, 2026-07-28). The protocol allows only
/// these two values, and a client that checks the result's schema (Claude Code) rejects the whole result for any other,
/// so none of the server's tools load.
public enum CacheScope: String, Sendable, Hashable, CaseIterable {
    /// Any client, or a cache shared between users, may reuse it.
    case `public`
    /// Only the client that asked may reuse it.
    case `private`
}

/// Static facts about a server: identity, instructions, revisions and caching hints.
public struct ServerConfiguration: Sendable {
    public var name: String
    public var version: String
    public var title: String?
    /// Server `instructions`. Some clients (Codex) only read the first 512 characters, so put
    /// the essentials first.
    public var instructions: String?
    /// Revisions to serve. Defaults to every revision the engine implements.
    public var supportedVersions: [ProtocolVersion]
    /// How long a stateless client may cache `tools/list` and `server/discover` (`ttlMs`).
    public var listTTL: Duration
    /// Who may reuse those results. Private by default: a server reached with the user's own credentials (a bearer
    /// token) mustn't have its answers kept by anything shared, even though the tool list is the same for every client.
    public var cacheScope: CacheScope
    /// Upper bound on concurrent legacy sessions; the least recently used is dropped beyond it.
    public var maxLegacySessions: Int

    public init(
        name: String, version: String, title: String? = nil, instructions: String? = nil,
        supportedVersions: [ProtocolVersion] = ProtocolVersion.all, listTTL: Duration = .seconds(300),
        cacheScope: CacheScope = .private, maxLegacySessions: Int = 64
    ) {
        self.name = name
        self.version = version
        self.title = title
        self.instructions = instructions
        self.supportedVersions = supportedVersions.sorted(by: >)
        self.listTTL = listTTL
        self.cacheScope = cacheScope
        self.maxLegacySessions = max(1, maxLegacySessions)
    }

    /// `{name, version, title}` as published in `serverInfo`.
    public var serverInfo: JSONValue {
        ClientInfo(name: name, version: version, title: title).jsonValue
    }

    var legacyVersions: [ProtocolVersion] { supportedVersions.filter { $0.era == .legacy } }
    var statelessVersions: [ProtocolVersion] { supportedVersions.filter { $0.era == .stateless } }

    /// Never negative: the protocol requires `ttlMs` ≥ 0, and a client that checks rejects the whole tool list otherwise.
    var listTTLMilliseconds: Int64 {
        let (seconds, attoseconds) = listTTL.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }
}
