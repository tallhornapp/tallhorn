import Foundation
import MCPCore
import MCPWire
import os

/// Where a handler writes its response. Implemented by the connection (and by tests).
public protocol HTTPResponseSink: Sendable {
    /// Sends a complete response. Returns `false` when the peer is gone.
    func send(_ response: HTTPResponse) async -> Bool
    /// Sends a streaming response head (no `Content-Length`); the connection closes after the stream.
    func startStream(_ head: HTTPResponse) async -> Bool
    /// Sends one chunk of a started stream.
    func sendChunk(_ data: Data) async -> Bool
}

/// Serves MCP's streamable HTTP binding on one path: validates the request (Host, Origin,
/// token, method, media types, header/body consistency, session), hands the message to the
/// engine and writes JSON, or SSE when the client accepts it and the request produces
/// notifications before its result.
public struct MCPHTTPHandler: Sendable {
    public static let sessionHeader = "Mcp-Session-Id"
    public static let protocolVersionHeader = "MCP-Protocol-Version"
    public static let methodHeader = "Mcp-Method"
    public static let nameHeader = "Mcp-Name"
    /// The largest body of a message other than `tools/call`, which alone carries a payload.
    public static let maxBodyWithoutPayload = 64 * 1024

    public let server: MCPServer
    public let authenticator: BearerTokenAuthenticator
    public let path: String
    private let logger = Logger(subsystem: "com.suite.mcp", category: "http")

    public init(server: MCPServer, authenticator: BearerTokenAuthenticator, path: String = "/mcp") {
        self.server = server
        self.authenticator = authenticator
        self.path = path
    }

    /// Handles one request on a server listening on `port`. `peer` names the transport connection it came on (one
    /// TCP connection): a request id must be unique on it, and a cancel sent on it finds its request directly.
    /// `bodyDecoded` runs once the body has been read into a message (or found not to be one), when the transport may
    /// give back the bytes it held for it.
    public func respond(
        to request: HTTPRequest, port: UInt16, peer: String? = nil, sink: some HTTPResponseSink,
        bodyDecoded: @Sendable () -> Void = {}
    ) async {
        switch validate(request, port: port) {
        case .failure(let failure):
            if let credentialID = failure.credentialID {
                await recordRefused(failure.response.status, credentialID: credentialID, peer: peer)
            }
            _ = await sink.send(failure.response)
        case .success(let credentialID):
            await dispatch(request, credentialID: credentialID, peer: peer, sink: sink, bodyDecoded: bodyDecoded)
        }
    }

    /// Records a request refused at the HTTP layer from a peer whose token checked out (a wrong method, media type or
    /// size, or a busy server), so every request a credential's holder sends leaves a record. Requests without a valid
    /// token are refused unrecorded: anyone on this Mac can send those.
    public func recordRefused(_ status: HTTPStatus, credentialID: String, peer: String?) async {
        await server.recordRefused(
            status: status.code,
            connection: ConnectionContext(transport: "http", credentialID: credentialID, peerID: peer))
    }

    // MARK: - Validation

    private func validate(_ request: HTTPRequest, port: UInt16) -> Result<String, HTTPFailure> {
        // Known before anything else is checked, so a refusal can say whose request it was.
        let credentialID = authenticator.authenticate(authorizationHeader: request.header("authorization"))
        guard request.path == path else {
            return .failure(HTTPFailure(.text(.notFound, "Not found"), credentialID: credentialID))
        }
        guard LoopbackOriginPolicy.isAllowedHost(request.header("host"), port: port) else {
            logger.notice("rejected request with a non-loopback Host header")
            return .failure(HTTPFailure(.text(.forbidden, "Host not allowed"), credentialID: credentialID))
        }
        guard (request.headers["origin"]?.count ?? 0) <= 1,
            LoopbackOriginPolicy.isAllowedOrigin(request.header("origin"), port: port)
        else {
            logger.notice("rejected request with a non-loopback Origin header")
            return .failure(HTTPFailure(.text(.forbidden, "Origin not allowed"), credentialID: credentialID))
        }
        guard let credentialID else {
            return .failure(
                HTTPFailure(
                    .text(.unauthorized, "Missing or invalid bearer token", headers: [("WWW-Authenticate", "Bearer")]),
                    credentialID: nil))
        }
        guard request.method == "POST" else {
            return .failure(
                HTTPFailure(
                    .text(.methodNotAllowed, "Use POST", headers: [("Allow", "POST")]), credentialID: credentialID))
        }
        let contentType = request.header("content-type")?.lowercased() ?? ""
        guard contentType.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json"
        else {
            return .failure(
                HTTPFailure(
                    .text(.unsupportedMediaType, "Content-Type must be application/json"), credentialID: credentialID))
        }
        if let accept = request.header("accept")?.lowercased(),
            !["application/json", "text/event-stream", "*/*", "application/*"].contains(where: accept.contains)
        {
            return .failure(
                HTTPFailure(
                    .text(.notAcceptable, "Accept application/json or text/event-stream"), credentialID: credentialID))
        }
        return .success(credentialID)
    }

    private struct HTTPFailure: Error {
        var response: HTTPResponse
        /// The credential the refused request presented, when it checked out.
        var credentialID: String?

        init(_ response: HTTPResponse, credentialID: String? = nil) {
            self.response = response
            self.credentialID = credentialID
        }
    }

    // MARK: - Dispatch

    private func dispatch(
        _ request: HTTPRequest, credentialID: String, peer: String?, sink: some HTTPResponseSink,
        bodyDecoded: @Sendable () -> Void
    ) async {
        // Until the session is known, rejections are recorded against the credential and connection.
        let unsessioned = ConnectionContext(transport: "http", credentialID: credentialID, peerID: peer)
        let message: JSONRPCMessage
        do {
            defer { bodyDecoded() }
            message = try JSONRPCMessage.decode(request.body)
        } catch {
            await server.recordRejected(nil, error: error, connection: unsessioned)
            _ = await sink.send(.json(.badRequest, JSONRPCMessage.error(id: nil, error: error).encoded()))
            return
        }
        // Only a tool call carries a payload. Anything else that's large is refused before it's served: a stream it
        // opens would keep the decoded body in memory for as long as it lasts.
        if request.body.count > Self.maxBodyWithoutPayload, message.method != "tools/call" {
            await recordRefused(.payloadTooLarge, credentialID: credentialID, peer: peer)
            _ = await sink.send(
                .text(.payloadTooLarge, "Only tools/call may send more than \(Self.maxBodyWithoutPayload) bytes"))
            return
        }
        if let mismatch = headerMismatch(request, message: message) {
            let error = JSONRPCError(code: JSONRPCError.headerMismatchCode, message: mismatch)
            await server.recordRejected(message, error: error, connection: unsessioned)
            _ = await sink.send(.json(.badRequest, JSONRPCMessage.error(id: message.id, error: error).encoded()))
            return
        }
        let stateless = MCPMeta.peek(MCPMeta.protocolVersionKey, in: message.params) != nil
        var sessionID: String?
        if !stateless, message.method != "initialize" {
            switch sessionCheck(request, message: message) {
            case .failure(let failure):
                let error = JSONRPCError(
                    code: JSONRPCError.invalidRequestCode,
                    message: String(decoding: failure.response.body, as: UTF8.self))
                await server.recordRejected(message, error: error, connection: unsessioned)
                _ = await sink.send(failure.response)
                return
            case .success(let id):
                sessionID = id
            }
        }
        let connection = ConnectionContext(
            transport: "http", credentialID: credentialID, sessionID: sessionID, peerID: peer)
        guard case .request(_, let method, _) = message else {
            _ = await server.handle(message, connection: connection)
            _ = await sink.send(HTTPResponse(status: .accepted))
            return
        }
        let wantsStream = (request.header("accept") ?? "").lowercased().contains("text/event-stream")
        if MCPServer.isStreamingMethod(method), !wantsStream {
            let error = JSONRPCError(
                code: JSONRPCError.invalidRequestCode, message: "\(method) needs Accept: text/event-stream")
            await server.recordRejected(message, error: error, connection: connection)
            _ = await sink.send(.json(.notAcceptable, JSONRPCMessage.error(id: message.id, error: error).encoded()))
            return
        }
        let writer = ResponseWriter(sink: sink, streamingAllowed: wantsStream)
        if MCPServer.isStreamingMethod(method) { _ = await writer.openStream(headers: []) }
        let reply = await server.handle(message, connection: connection) { notification in
            await writer.notify(notification)
        }
        var headers: [(String, String)] = []
        if let newSession = reply.sessionID { headers.append((Self.sessionHeader, newSession)) }
        await writer.finish(reply.message, headers: headers)
    }

    /// 2026-07-28 clients mirror parts of the body in headers so intermediaries can route
    /// without parsing JSON; a mismatch means someone is lying.
    private func headerMismatch(_ request: HTTPRequest, message: JSONRPCMessage) -> String? {
        let bodyVersion = MCPMeta.peek(MCPMeta.protocolVersionKey, in: message.params)?.stringValue
        if let header = request.header(Self.protocolVersionHeader) {
            if let bodyVersion, header != bodyVersion {
                return "\(Self.protocolVersionHeader) header does not match _meta protocolVersion"
            }
            if bodyVersion == nil, !server.configuration.supportedVersions.contains(ProtocolVersion(rawValue: header)) {
                return "Unsupported \(Self.protocolVersionHeader): \(header)"
            }
        }
        if let header = request.header(Self.methodHeader), header != message.method {
            return "\(Self.methodHeader) header does not match the body"
        }
        if let header = request.header(Self.nameHeader), header != message.params?["name"]?.stringValue {
            return "\(Self.nameHeader) header does not match the body"
        }
        return nil
    }

    /// Legacy-era messages after `initialize` must name a live session.
    private func sessionCheck(_ request: HTTPRequest, message: JSONRPCMessage) -> Result<String?, HTTPFailure> {
        guard let id = request.header(Self.sessionHeader) else {
            // Discovery and ping make sense before a session exists. Stateless clients' notifications may carry no
            // `_meta`: a cancel among them is matched by credential and, when it says, the client's name.
            if case .notification = message { return .success(nil) }
            if ["ping", "server/discover"].contains(message.method ?? "") { return .success(nil) }
            return .failure(HTTPFailure(.text(.badRequest, "Missing \(Self.sessionHeader); send initialize first")))
        }
        guard server.hasSession(id) else {
            return .failure(HTTPFailure(.text(.notFound, "Unknown or expired session; send initialize again")))
        }
        return .success(id)
    }
}

/// Chooses JSON or SSE for one response: JSON unless a notification arrives before the result
/// and the client accepts `text/event-stream`. Serializes writes from concurrent emitters.
actor ResponseWriter {
    private let sink: any HTTPResponseSink
    private let streamingAllowed: Bool
    private var streaming = false
    private var finished = false

    init(sink: any HTTPResponseSink, streamingAllowed: Bool) {
        self.sink = sink
        self.streamingAllowed = streamingAllowed
    }

    static func event(_ message: JSONRPCMessage) -> Data {
        Data("event: message\ndata: ".utf8) + message.encoded() + Data("\n\n".utf8)
    }

    func openStream(headers: [(String, String)]) async -> Bool {
        guard streamingAllowed, !streaming, !finished else { return streaming }
        streaming = true
        let head = HTTPResponse(status: .ok, headers: [("Content-Type", "text/event-stream")] + headers)
        return await sink.startStream(head)
    }

    /// Notifications without SSE support are dropped: a JSON response can't carry them.
    func notify(_ message: JSONRPCMessage) async {
        guard !finished, await openStream(headers: []) else { return }
        _ = await sink.sendChunk(Self.event(message))
    }

    func finish(_ message: JSONRPCMessage?, headers: [(String, String)]) async {
        guard !finished else { return }
        finished = true
        if streaming {
            if let message { _ = await sink.sendChunk(Self.event(message)) }
            return
        }
        guard let message else {
            // A cancelled request has no response; end the HTTP exchange anyway.
            _ = await sink.send(HTTPResponse(status: .accepted, headers: headers))
            return
        }
        _ = await sink.send(.json(.ok, message.encoded(), headers: headers))
    }
}
