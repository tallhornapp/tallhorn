import Foundation
import MCPWire

/// The per-request facts the era router settles before dispatch: which era, which revision, and
/// who the client says it is. Everything era-specific in the engine goes through this file.
struct RequestEnvelope: Sendable {
    var era: ProtocolEra
    var version: ProtocolVersion
    var client: ClientInfo?
    var capabilities: JSONValue
}

/// A legacy (initialize-based) session.
struct LegacySession: Sendable {
    let id: String
    let version: ProtocolVersion
    let client: ClientInfo?
    let capabilities: JSONValue
    var initialized = false
    var lastUsed: UInt64
}

/// Era-specific rules.
enum EraRules {
    /// Methods each era serves. `initialize` is handled before routing.
    static func serves(_ method: String, in era: ProtocolEra) -> Bool {
        switch era {
        case .legacy: ["ping", "tools/list", "tools/call"].contains(method)
        case .stateless:
            ["ping", "server/discover", "tools/list", "tools/call", "subscriptions/listen"].contains(method)
        }
    }

    /// Methods whose response is a stream of notifications (SSE on HTTP).
    static let streamingMethods: Set<String> = ["subscriptions/listen"]

    /// Adds the members a stateless result always carries.
    static func finish(_ result: [String: JSONValue], era: ProtocolEra) -> JSONValue {
        guard era == .stateless else { return .object(result) }
        var result = result
        result["resultType"] = "complete"
        return .object(result)
    }

    /// Adds cache hints to cacheable stateless results (`tools/list`, `server/discover`).
    static func cacheable(
        _ result: [String: JSONValue], era: ProtocolEra, configuration: ServerConfiguration
    ) -> [String: JSONValue] {
        guard era == .stateless else { return result }
        var result = result
        result["ttlMs"] = .int(configuration.listTTLMilliseconds)
        result["cacheScope"] = .string(configuration.cacheScope.rawValue)
        return result
    }

    /// Reads a stateless request's `_meta`, or `nil` when the request isn't stateless.
    static func statelessEnvelope(
        params: JSONValue?, configuration: ServerConfiguration
    ) -> Result<RequestEnvelope, JSONRPCError>? {
        let meta = MCPMeta.peek(params)
        guard let rawVersion = meta[MCPMeta.protocolVersionKey] else { return nil }
        let supported = configuration.statelessVersions
        guard let string = rawVersion.stringValue, supported.contains(ProtocolVersion(rawValue: string)) else {
            return .failure(unsupportedVersion(requested: rawVersion, configuration: configuration))
        }
        guard let capabilities = meta[MCPMeta.clientCapabilitiesKey], capabilities.objectValue != nil else {
            return .failure(
                JSONRPCError(
                    code: JSONRPCError.invalidParamsCode,
                    message: "Missing _meta \"\(MCPMeta.clientCapabilitiesKey)\" object"))
        }
        return .success(
            RequestEnvelope(
                era: .stateless, version: ProtocolVersion(rawValue: string),
                client: ClientInfo(json: meta[MCPMeta.clientInfoKey]), capabilities: capabilities))
    }

    static func unsupportedVersion(requested: JSONValue, configuration: ServerConfiguration) -> JSONRPCError {
        JSONRPCError(
            code: JSONRPCError.unsupportedProtocolVersionCode,
            message: "Unsupported protocol version",
            data: [
                "requested": requested,
                "supported": .array(configuration.supportedVersions.map { .string($0.rawValue) }),
            ])
    }

    /// Picks the legacy revision to answer `initialize` with: the client's if we speak it,
    /// otherwise our newest legacy revision (the client then decides whether to continue).
    static func negotiateLegacy(_ requested: String, configuration: ServerConfiguration) -> ProtocolVersion? {
        let legacy = configuration.legacyVersions
        let version = ProtocolVersion(rawValue: requested)
        return legacy.contains(version) ? version : legacy.first
    }
}
