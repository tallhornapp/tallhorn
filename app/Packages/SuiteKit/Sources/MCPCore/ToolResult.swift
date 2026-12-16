import Foundation
import MCPWire

/// The code at the start of an error result's text (`denied: …`). Apps may add their own codes
/// in an extension; the ones here are the generic set.
public struct ToolErrorCode: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral,
    CustomStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public static let denied: ToolErrorCode = "denied"
    public static let notFound: ToolErrorCode = "not_found"
    public static let invalidArgument: ToolErrorCode = "invalid_argument"
    public static let timeout: ToolErrorCode = "timeout"
    public static let userRejected: ToolErrorCode = "user_rejected"
    public static let appUnavailable: ToolErrorCode = "app_unavailable"
    public static let limitExceeded: ToolErrorCode = "limit_exceeded"
    public static let cancelled: ToolErrorCode = "cancelled"
    public static let internalError: ToolErrorCode = "internal"

    public var description: String { rawValue }
}

/// An execution problem, reported to the client as an `isError: true` result (never as a
/// JSON-RPC error), so the model can read it and adjust.
public struct ToolFailure: Error, Sendable, Hashable {
    public var code: ToolErrorCode
    /// Actionable, human-readable text. Must not contain secrets; redaction runs over it anyway.
    public var message: String
    /// Conforming `structuredContent` for tools that declare an `outputSchema`. When `nil`, the
    /// engine supplies `{"error": {"code", "message"}}`.
    public var structuredContent: JSONValue?

    public init(_ code: ToolErrorCode, _ message: String, structuredContent: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.structuredContent = structuredContent
    }

    /// The default structured form of an error.
    public var errorObject: JSONValue {
        ["error": ["code": .string(code.rawValue), "message": .string(message)]]
    }
}

/// One content block of a tool result. Only text is produced by this framework.
public enum ToolContent: Sendable, Hashable {
    case text(String)

    public var jsonValue: JSONValue {
        switch self {
        case .text(let text): ["type": "text", "text": .string(text)]
        }
    }

    public var text: String {
        switch self {
        case .text(let text): text
        }
    }
}

/// The outcome of a `tools/call`.
public struct ToolResult: Sendable, Hashable {
    public var content: [ToolContent]
    public var structuredContent: JSONValue?
    public var isError: Bool
    /// The error code when `isError` is set.
    public var errorCode: ToolErrorCode?
    /// The error message (without the code prefix) when `isError` is set.
    public var errorMessage: String?
    /// Whether `content` is just `structuredContent` as JSON text. Redaction regenerates the
    /// text from the redacted value instead of scrubbing it.
    public var textMirrorsStructuredContent: Bool

    public init(
        content: [ToolContent], structuredContent: JSONValue? = nil, isError: Bool = false,
        errorCode: ToolErrorCode? = nil
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
        self.errorCode = errorCode
        self.errorMessage = isError ? content.first?.text : nil
        self.textMirrorsStructuredContent = false
    }

    /// A structured result, mirrored as JSON text because clients differ on which one they show the model.
    public static func structured(_ value: JSONValue) -> ToolResult {
        var result = ToolResult(content: [.text(value.jsonText)], structuredContent: value)
        result.textMirrorsStructuredContent = true
        return result
    }

    /// A plain text result.
    public static func text(_ text: String) -> ToolResult {
        ToolResult(content: [.text(text)])
    }

    /// An error result whose text starts with the failure's code.
    public init(failure: ToolFailure) {
        self.init(
            content: [.text("\(failure.code.rawValue): \(failure.message)")],
            structuredContent: failure.structuredContent, isError: true, errorCode: failure.code)
        self.errorMessage = failure.message
    }

    /// Rebuilds the text mirror after `structuredContent` changed.
    public mutating func refreshTextMirror() {
        guard textMirrorsStructuredContent, let structuredContent else { return }
        content = [.text(structuredContent.jsonText)]
    }

    /// The result as it appears on the wire (without era-specific members).
    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "content": .array(content.map(\.jsonValue)),
            "isError": .bool(isError),
        ]
        if let structuredContent { object["structuredContent"] = structuredContent }
        return .object(object)
    }
}
