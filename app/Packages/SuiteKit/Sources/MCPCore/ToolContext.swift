import Foundation
import MCPWire
import Synchronization

/// The client's self-reported identity (`clientInfo`). Never proof of anything.
public struct ClientInfo: Sendable, Hashable {
    public var name: String
    public var version: String?
    public var title: String?

    public init(name: String, version: String? = nil, title: String? = nil) {
        self.name = name
        self.version = version
        self.title = title
    }

    /// Reads `{name, version, title}`; `nil` when there is no usable name. The strings are shown in approval
    /// prompts, so they're sanitized: control, format and bidi characters removed, whitespace collapsed, combining
    /// marks capped, length capped. A client can't draw a fake prompt with newlines, reorder text with bidi overrides
    /// or paint over the prompt with stacked marks.
    public init?(json: JSONValue?) {
        guard let name = json?["name"]?.stringValue.map({ Self.sanitized($0, limit: Self.maxNameLength) }),
            !name.isEmpty
        else { return nil }
        self.init(
            name: name, version: json?["version"]?.stringValue.map { Self.sanitized($0, limit: 32) },
            title: json?["title"]?.stringValue.map { Self.sanitized($0, limit: Self.maxNameLength) })
    }

    public static let maxNameLength = 64

    /// `text` as one display line (`DisplayText.line`): no control or format characters, runs of whitespace as one
    /// space, at most `DisplayText.maxMarksPerCharacter` combining marks per character, at most `limit` scalars.
    public static func sanitized(_ text: String, limit: Int) -> String {
        DisplayText.line(text, limit: limit)
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = ["name": .string(name)]
        if let version { object["version"] = .string(version) }
        if let title { object["title"] = .string(title) }
        return .object(object)
    }
}

/// What the transport knows about the peer that sent a message.
public struct ConnectionContext: Sendable, Hashable {
    /// Transport name, for example `http`.
    public var transport: String
    /// Which credential (bearer token id) authenticated the peer, if any.
    public var credentialID: String?
    /// Legacy-era session id (`Mcp-Session-Id`).
    public var sessionID: String?
    /// A cryptographically verified peer identity (code signature), when the transport checks one.
    public var verifiedIdentity: String?
    /// The transport connection that carried the message (one TCP connection, for example). Stateless requests carry
    /// no session, and clients that share a credential share nothing else, so this is what tells them apart.
    public var peerID: String?

    public init(
        transport: String, credentialID: String? = nil, sessionID: String? = nil, verifiedIdentity: String? = nil,
        peerID: String? = nil
    ) {
        self.transport = transport
        self.credentialID = credentialID
        self.sessionID = sessionID
        self.verifiedIdentity = verifiedIdentity
        self.peerID = peerID
    }

    /// Where a request id must be unique, and where a cancel finds its request directly: the legacy session, or for a
    /// stateless request the transport connection that carried it. Clients share a credential (one bearer token), so a
    /// credential-wide scope would let one client block another's request by reusing its id. A transport that serves
    /// one request at a time per connection (HTTP) delivers a stateless client's cancel on another connection, so
    /// `MCPServer` then matches it by `credentialScope` and the client's name (`InFlightRegistry.cancel(id:sentBy:)`).
    public var cancellationScope: String {
        if let sessionID { return "session:\(sessionID)" }
        return "\(transport):\(credentialID ?? "-"):\(peerID ?? "-")"
    }

    /// The transport, credential and verified identity a request came with: what one client's stateless requests have
    /// in common whichever connection carries them.
    public var credentialScope: String {
        "\(transport):\(credentialID ?? "-"):\(verifiedIdentity ?? "-")"
    }
}

/// A typed key for `RequestAnnotations`.
public protocol RequestAnnotationKey {
    associatedtype Value: Sendable
}

/// Facts that layers attach to a request while it runs (the policy decision, the resource it
/// touched, how many items it returned) so the request's single audit record can include them.
public final class RequestAnnotations: Sendable {
    private let storage = Mutex<[ObjectIdentifier: any Sendable]>([:])

    public init() {}

    public subscript<Key: RequestAnnotationKey>(key: Key.Type) -> Key.Value? {
        get { storage.withLock { $0[ObjectIdentifier(key)] as? Key.Value } }
        set { storage.withLock { $0[ObjectIdentifier(key)] = newValue } }
    }
}

/// The resource a request acted on, for the audit log.
public struct ResourceAnnotation: Sendable, Hashable {
    public var connectionID: String?
    public var namespace: String?

    public init(connectionID: String? = nil, namespace: String? = nil) {
        self.connectionID = connectionID
        self.namespace = namespace
    }
}

/// `ResourceAnnotation` key.
public enum ResourceAnnotationKey: RequestAnnotationKey {
    public typealias Value = ResourceAnnotation
}

/// Number of items a request returned or affected, for the audit log.
public enum ItemCountAnnotationKey: RequestAnnotationKey {
    public typealias Value = Int
}

/// Set when a tool that isn't read-only starts running (the policy let it): a request cancelled after that may have
/// changed something before it stopped, and the audit log tells it apart from one cancelled before it ran.
public enum ChangeStartedKey: RequestAnnotationKey {
    public typealias Value = Bool
}

/// Sends `notifications/progress` for a request that carried a `progressToken`; a no-op otherwise.
///
/// Progress values must increase, so reports that don't are dropped. Reports after the request
/// finished are dropped too.
public final class ProgressReporter: Sendable {
    private struct State {
        var last: Double?
        var finished = false
    }

    public let token: JSONValue?
    private let emit: @Sendable (JSONRPCMessage) async -> Void
    private let state = Mutex(State())

    public init(token: JSONValue?, emit: @escaping @Sendable (JSONRPCMessage) async -> Void) {
        self.token = token
        self.emit = emit
    }

    /// A reporter that discards everything.
    public static var disabled: ProgressReporter { ProgressReporter(token: nil) { _ in } }

    /// Whether the client asked for progress.
    public var isEnabled: Bool { token != nil }

    /// Reports progress (and optionally a total and message) if the client asked for it.
    public func report(_ progress: Double, total: Double? = nil, message: String? = nil) async {
        guard let token else { return }
        let accepted = state.withLock { state in
            guard !state.finished, state.last.map({ progress > $0 }) ?? true else { return false }
            state.last = progress
            return true
        }
        guard accepted else { return }
        var params: [String: JSONValue] = ["progressToken": token, "progress": .double(progress)]
        if let total { params["total"] = .double(total) }
        if let message { params["message"] = .string(message) }
        await emit(.notification(method: "notifications/progress", params: .object(params)))
    }

    /// Stops further reports; called when the request's response is sent.
    public func finish() {
        state.withLock { $0.finished = true }
    }
}

/// Everything a tool handler (and interceptors) know about the call in progress.
///
/// Cancellation arrives as ordinary `Task` cancellation: check `Task.isCancelled` or use
/// cancellation-aware APIs.
public struct ToolContext: Sendable {
    public let requestID: JSONRPCID
    public let toolName: String
    public let protocolVersion: ProtocolVersion
    public let client: ClientInfo?
    /// The client's declared capabilities (legacy `initialize` or stateless `_meta`).
    public let clientCapabilities: JSONValue
    public let connection: ConnectionContext
    public let progress: ProgressReporter
    public let annotations: RequestAnnotations

    public init(
        requestID: JSONRPCID, toolName: String, protocolVersion: ProtocolVersion, client: ClientInfo?,
        clientCapabilities: JSONValue = [:], connection: ConnectionContext,
        progress: ProgressReporter = .disabled, annotations: RequestAnnotations = RequestAnnotations()
    ) {
        self.requestID = requestID
        self.toolName = toolName
        self.protocolVersion = protocolVersion
        self.client = client
        self.clientCapabilities = clientCapabilities
        self.connection = connection
        self.progress = progress
        self.annotations = annotations
    }
}
