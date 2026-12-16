import Foundation
import MCPWire

/// The logic of an app's stdio MCP helper (`bison-mcp`).
///
/// M0 behaviour: the in-app MCP host doesn't exist yet (milestone M6), so every request gets an
/// actionable JSON-RPC error instead of silence — an agent that installed the helper early sees
/// a clear message rather than a hang. Notifications are ignored, as the protocol requires.
public struct StdioRelay: Sendable {
    public let appName: String

    public init(appName: String) { self.appName = appName }

    /// Code returned while the app-side server is unavailable (app-specific range, ≤ -33000).
    public static let unavailableCode = -33001

    /// Produces the reply for one input line, or `nil` when no reply is due.
    public func reply(toLine line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage.decode(Data(trimmed.utf8))
        } catch {
            return Self.line(.error(id: nil, error: error))
        }
        guard case .request(let id, _, _) = message else { return nil }
        let error = JSONRPCError(
            code: Self.unavailableCode,
            message: "\(appName)'s MCP server isn't available in this build yet."
        )
        return Self.line(.error(id: id, error: error))
    }

    /// Reads newline-delimited messages until EOF and writes replies, one per line.
    public func run(input: FileHandle, output: FileHandle) {
        var buffer = Data()
        while case let chunk = input.availableData, !chunk.isEmpty {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if let reply = reply(toLine: String(decoding: lineData, as: UTF8.self)) {
                    output.write(Data((reply + "\n").utf8))
                }
            }
        }
        if !buffer.isEmpty, let reply = reply(toLine: String(decoding: buffer, as: UTF8.self)) {
            output.write(Data((reply + "\n").utf8))
        }
    }

    private static func line(_ message: JSONRPCMessage) -> String {
        String(decoding: message.encoded(), as: UTF8.self)
    }
}
