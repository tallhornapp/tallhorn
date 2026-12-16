import Foundation

/// A parsed HTTP/1.x request.
public struct HTTPRequest: Sendable, Hashable {
    public var method: String
    /// Request target without the query string.
    public var path: String
    /// `HTTP/1.1` or `HTTP/1.0`.
    public var version: String
    /// Header values by lowercased name, in arrival order.
    public var headers: [String: [String]]
    public var body: Data

    public init(
        method: String, path: String, version: String = "HTTP/1.1", headers: [String: [String]] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.version = version
        self.headers = headers
        self.body = body
    }

    /// The single value of a header, or `nil` when it's absent.
    public func header(_ name: String) -> String? {
        headers[name.lowercased()]?.first
    }

    /// Whether the connection stays open after the response (HTTP/1.1 default, HTTP/1.0 opt-in).
    public var keepAlive: Bool {
        let tokens = (header("connection") ?? "").lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if tokens.contains("close") { return false }
        return version == "HTTP/1.1" || tokens.contains("keep-alive")
    }
}

/// An HTTP status the transport uses.
public struct HTTPStatus: Sendable, Hashable {
    public var code: Int
    public var reason: String

    public init(_ code: Int, _ reason: String) {
        self.code = code
        self.reason = reason
    }

    public static let ok = HTTPStatus(200, "OK")
    public static let accepted = HTTPStatus(202, "Accepted")
    public static let badRequest = HTTPStatus(400, "Bad Request")
    public static let unauthorized = HTTPStatus(401, "Unauthorized")
    public static let forbidden = HTTPStatus(403, "Forbidden")
    public static let notFound = HTTPStatus(404, "Not Found")
    public static let methodNotAllowed = HTTPStatus(405, "Method Not Allowed")
    public static let notAcceptable = HTTPStatus(406, "Not Acceptable")
    public static let requestTimeout = HTTPStatus(408, "Request Timeout")
    public static let lengthRequired = HTTPStatus(411, "Length Required")
    public static let payloadTooLarge = HTTPStatus(413, "Content Too Large")
    public static let unsupportedMediaType = HTTPStatus(415, "Unsupported Media Type")
    public static let headersTooLarge = HTTPStatus(431, "Request Header Fields Too Large")
    public static let serviceUnavailable = HTTPStatus(503, "Service Unavailable")
    public static let versionNotSupported = HTTPStatus(505, "HTTP Version Not Supported")
}

/// An HTTP response head plus an optional body.
public struct HTTPResponse: Sendable, Hashable {
    public var status: HTTPStatus
    /// Header fields in the order they are written.
    public var headers: [(String, String)]
    public var body: Data

    public init(status: HTTPStatus, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// A plain-text response.
    public static func text(_ status: HTTPStatus, _ text: String, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(
            status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers, body: Data(text.utf8))
    }

    /// A JSON response.
    public static func json(_ status: HTTPStatus = .ok, _ body: Data, headers: [(String, String)] = []) -> HTTPResponse
    {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json")] + headers, body: body)
    }

    /// The first value of a header, matched case-insensitively.
    public func value(of name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }

    /// Serializes the response. `streaming` omits `Content-Length` (the body follows as SSE until close).
    public func serialized(keepAlive: Bool, streaming: Bool = false) -> Data {
        var head = "HTTP/1.1 \(status.code) \(status.reason)\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if !streaming { head += "Content-Length: \(body.count)\r\n" }
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        head += "Connection: \(keepAlive && !streaming ? "keep-alive" : "close")\r\n\r\n"
        return Data(head.utf8) + body
    }

    public static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        lhs.status == rhs.status && lhs.body == rhs.body
            && lhs.headers.map { [$0.0, $0.1] } == rhs.headers.map { [$0.0, $0.1] }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(status)
        hasher.combine(body)
        for (name, value) in headers {
            hasher.combine(name)
            hasher.combine(value)
        }
    }
}

/// Incremental HTTP/1.x request parser with size limits.
public struct HTTPRequestParser: Sendable {
    /// The outcome of one `parse` call.
    public enum Result: Sendable, Hashable {
        case needMore
        case request(HTTPRequest)
        /// The request is unacceptable; respond with `status` and close the connection.
        case failure(HTTPStatus, String)
    }

    public var maxHeaderBytes: Int
    public var maxBodyBytes: Int
    /// Checked once the headers are in but the body isn't: returning false refuses the request with 401 before
    /// the server buffers a body from a peer that can't authenticate. Complete requests skip it (the handler decides).
    public var admitsBody: (@Sendable (_ headers: [String: [String]]) -> Bool)?

    public init(
        maxHeaderBytes: Int = 16 * 1024, maxBodyBytes: Int = 10 * 1024 * 1024,
        admitsBody: (@Sendable (_ headers: [String: [String]]) -> Bool)? = nil
    ) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
        self.admitsBody = admitsBody
    }

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    /// Parses one request from the front of `buffer`, removing its bytes when complete.
    public func parse(_ buffer: inout Data) -> Result {
        guard let terminator = buffer.range(of: Self.headerTerminator) else {
            return buffer.count > maxHeaderBytes ? .failure(.headersTooLarge, "Header section too large") : .needMore
        }
        let headEnd = terminator.lowerBound - buffer.startIndex
        guard headEnd <= maxHeaderBytes else { return .failure(.headersTooLarge, "Header section too large") }
        guard let head = String(data: buffer[buffer.startIndex..<terminator.lowerBound], encoding: .utf8) else {
            return .failure(.badRequest, "Header section is not UTF-8")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, requestLine[1].hasPrefix("/") else {
            return .failure(.badRequest, "Malformed request line")
        }
        let version = String(requestLine[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .failure(.versionNotSupported, "Only HTTP/1.1 is supported")
        }
        guard let headers = Self.fields(lines) else { return .failure(.badRequest, "Malformed header line") }
        if headers["transfer-encoding"] != nil {
            return .failure(.lengthRequired, "Chunked request bodies are not supported; send Content-Length")
        }
        if (headers["host"]?.count ?? 0) > 1 { return .failure(.badRequest, "Duplicate Host header") }
        let lengths = Set(headers["content-length"] ?? [])
        guard lengths.count <= 1 else { return .failure(.badRequest, "Conflicting Content-Length headers") }
        var contentLength = 0
        if let raw = lengths.first {
            guard let value = Int(raw), value >= 0, raw.allSatisfy(\.isASCII) else {
                return .failure(.badRequest, "Invalid Content-Length")
            }
            contentLength = value
        }
        guard contentLength <= maxBodyBytes else {
            return .failure(.payloadTooLarge, "Request body exceeds \(maxBodyBytes) bytes")
        }
        let bodyStart = terminator.upperBound
        guard buffer.endIndex - bodyStart >= contentLength else {
            if let admitsBody, !admitsBody(headers) { return .failure(.unauthorized, "Unauthorized") }
            return .needMore
        }
        let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
        buffer.removeSubrange(buffer.startIndex..<(bodyStart + contentLength))
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
        return .request(
            HTTPRequest(
                method: String(requestLine[0]), path: path ?? target, version: version, headers: headers, body: body))
    }

    /// The header fields of the request at the front of `buffer`, once its header section is complete and well
    /// formed; nil before that. Nothing is consumed. The transport uses it to tell whether a request it's reading, or
    /// refusing, presented a valid token.
    public func headers(in buffer: Data) -> [String: [String]]? {
        guard let terminator = buffer.range(of: Self.headerTerminator),
            terminator.lowerBound - buffer.startIndex <= maxHeaderBytes,
            let head = String(data: buffer[buffer.startIndex..<terminator.lowerBound], encoding: .utf8)
        else { return nil }
        return Self.fields(head.components(separatedBy: "\r\n").dropFirst())
    }

    /// The Authorization field's value in the header section at the front of `buffer`, read leniently: within the
    /// header limit, however malformed the rest is (or not UTF-8). A refused request can then still say whose it was;
    /// nil without one.
    public func authorization(in buffer: Data) -> String? {
        let head = buffer.prefix(maxHeaderBytes)
        let end = head.range(of: Self.headerTerminator)?.lowerBound ?? head.endIndex
        let text = String(decoding: head[head.startIndex..<end], as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":"),
                line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "authorization"
            else { continue }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// Header lines as fields by lowercased name, in arrival order; nil when a line is malformed.
    private static func fields(_ lines: some Sequence<String>) -> [String: [String]]? {
        var headers: [String: [String]] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                !line[line.startIndex..<colon].contains(where: \.isWhitespace)
            else {
                return nil
            }
            let name = line[line.startIndex..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name, default: []].append(value)
        }
        return headers
    }
}
