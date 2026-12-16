import Foundation
import MCPCore

/// How a request was settled, as the audit log shows it.
public enum AuditDecision: String, Sendable, Hashable, CaseIterable {
    case allowed
    case confirmed
    case deniedByPolicy
    case rejectedByUser
    case timeout
    /// The client cancelled the request or went away before it finished (while waiting for approval, for example).
    case cancelled
    /// The request failed (protocol error, tool error); see `errorCode`.
    case error
    /// The client cancelled a request that can change something after it had started running: it may have partly
    /// happened (a multi-document write stopped halfway, for example).
    case interrupted
}

/// One audited request. Holds redacted, truncated arguments and never results or document bodies.
public struct AuditRecord: Sendable, Hashable, Identifiable {
    /// Assigned by the store on append.
    public var id: Int64?
    public var timestamp: Date
    /// Self-reported by the client.
    public var clientName: String
    public var clientVersion: String?
    /// Set only when a transport verified the peer (code signature).
    public var verifiedIdentity: String?
    public var transport: String
    public var connectionID: String?
    public var namespace: String?
    /// JSON-RPC method (`tools/call`, `tools/list`, …).
    public var method: String
    public var tool: String?
    /// Redacted arguments as JSON, at most `AuditStore.argumentLimit` bytes.
    public var arguments: String?
    public var decision: AuditDecision
    /// Items returned or affected, when the tool reported it.
    public var itemCount: Int?
    public var durationMilliseconds: Int64
    public var errorCode: String?

    public init(
        id: Int64? = nil, timestamp: Date, clientName: String, clientVersion: String? = nil,
        verifiedIdentity: String? = nil, transport: String, connectionID: String? = nil, namespace: String? = nil,
        method: String, tool: String? = nil, arguments: String? = nil, decision: AuditDecision,
        itemCount: Int? = nil, durationMilliseconds: Int64 = 0, errorCode: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.verifiedIdentity = verifiedIdentity
        self.transport = transport
        self.connectionID = connectionID
        self.namespace = namespace
        self.method = method
        self.tool = tool
        self.arguments = arguments
        self.decision = decision
        self.itemCount = itemCount
        self.durationMilliseconds = durationMilliseconds
        self.errorCode = errorCode
    }

    /// The client's self-reported name as it may be drawn (`DisplayText.line`).
    public var displayClientName: String { DisplayText.line(clientName, limit: Self.displayLimit) }

    /// The namespace the client named, as it may be drawn: agents choose it, and stacked combining marks or
    /// invisible characters in it mustn't paint over or reorder the rows around it.
    public var displayNamespace: String? { namespace.map { DisplayText.line($0, limit: Self.displayLimit) } }

    /// The tool, or for other requests the method, as it may be drawn: one line, like the client's name. A refused
    /// request records whatever name it sent.
    public var displayTool: String { DisplayText.line(tool ?? method, limit: Self.nameDisplayLimit) }

    /// The recorded arguments as they may be drawn: line breaks kept, invisible characters shown as ‹U+XXXX›, combining
    /// marks capped, at most `argumentsDisplayLimit` scalars.
    public var displayArguments: String? {
        arguments.map { DisplayText.block($0, limit: Self.argumentsDisplayLimit) }
    }

    static let displayLimit = 400
    static let nameDisplayLimit = 64
    /// Room for every stored byte of arguments (`AuditStore.argumentLimit`) as ASCII.
    static let argumentsDisplayLimit = AuditStore.argumentLimit
}

/// Filters for reading the audit log. Empty filters match everything.
public struct AuditQuery: Sendable, Hashable {
    /// Matches client names containing this text, ignoring case.
    public var clientName: String?
    public var connectionID: String?
    public var decisions: Set<AuditDecision>
    /// Inclusive lower bound.
    public var from: Date?
    /// Exclusive upper bound.
    public var until: Date?
    public var limit: Int
    public var offset: Int

    public init(
        clientName: String? = nil, connectionID: String? = nil, decisions: Set<AuditDecision> = [],
        from: Date? = nil, until: Date? = nil, limit: Int = 1000, offset: Int = 0
    ) {
        self.clientName = clientName
        self.connectionID = connectionID
        self.decisions = decisions
        self.from = from
        self.until = until
        self.limit = limit
        self.offset = offset
    }
}
