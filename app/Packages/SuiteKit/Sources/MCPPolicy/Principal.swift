import Foundation
import MCPCore

/// Who is calling: the client's self-reported identity plus what the transport established.
///
/// `clientName` and `clientVersion` are claims, not proof. Only `verifiedIdentity` (set by a
/// transport that checks code signatures) is evidence; over HTTP it is always `nil`.
public struct Principal: Sendable, Hashable {
    /// Placeholder for clients that sent no name.
    public static let unknownClientName = "Unknown client"

    public var clientName: String
    public var clientVersion: String?
    public var transport: String
    public var credentialID: String?
    public var sessionID: String?
    public var verifiedIdentity: String?

    public init(
        clientName: String, clientVersion: String? = nil, transport: String, credentialID: String? = nil,
        sessionID: String? = nil, verifiedIdentity: String? = nil
    ) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.transport = transport
        self.credentialID = credentialID
        self.sessionID = sessionID
        self.verifiedIdentity = verifiedIdentity
    }

    /// The principal behind a tool call.
    public init(context: ToolContext) {
        self.init(
            clientName: context.client?.name ?? Self.unknownClientName, clientVersion: context.client?.version,
            transport: context.connection.transport, credentialID: context.connection.credentialID,
            sessionID: context.connection.sessionID, verifiedIdentity: context.connection.verifiedIdentity)
    }

    /// Whether a transport verified the peer's identity.
    public var isVerified: Bool { verifiedIdentity != nil }

    /// Stable key for rate limits, lockouts and grants: transport, credential and verified identity. The
    /// self-reported name is left out on purpose; otherwise a client could reset its lockout by renaming itself.
    public var key: String {
        "\(transport)|\(credentialID ?? "-")|\(verifiedIdentity ?? "-")"
    }

    /// Name for UI and logs, labelled when unverified.
    public var displayName: String {
        let version = clientVersion.map { " \($0)" } ?? ""
        return isVerified ? "\(clientName)\(version)" : "\(clientName)\(version) (unverified)"
    }

    /// The self-reported name and version as one line that's safe to draw (`DisplayText.line`).
    public var displayClient: String {
        DisplayText.line([clientName, clientVersion].compactMap(\.self).joined(separator: " "), limit: 100)
    }
}
