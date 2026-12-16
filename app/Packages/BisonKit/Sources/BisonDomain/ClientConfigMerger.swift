import Foundation

/// Whether a client's config file already has Bison's server entry (MCP-14 status indicator).
public enum ClientConfigStatus: String, Hashable, Sendable {
    /// No entry under the server name.
    case notConfigured
    /// The entry matches what Bison would write (same URL and token).
    case configured
    /// An entry exists but differs, typically after the token was regenerated or the port changed.
    case needsUpdate
}

/// Why a config file can't be edited safely. Bison never overwrites a file it can't parse.
public enum ClientConfigMergeError: Error, Hashable, Sendable {
    case invalidJSON
    case rootNotObject
    case containerNotObject(key: String)
    case duplicateKey(String)

    public var message: String {
        switch self {
        case .invalidJSON:
            String(localized: "clientConfigMerger.theConfigFileIsnt", defaultValue: "The config file isn't valid JSON.")
        case .rootNotObject:
            String(
                localized: "clientConfigMerger.theConfigFileDoesnt",
                defaultValue: "The config file doesn't contain a JSON object.")
        case .containerNotObject(let key):
            String(
                localized: "clientConfigMerger.inTheConfigFile",
                defaultValue: "“\(key)” in the config file isn't a JSON object.")
        case .duplicateKey(let key):
            String(
                localized: "clientConfigMerger.theConfigFileLists",
                defaultValue: "The config file lists “\(key)” more than once.")
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .invalidJSON:
            String(
                localized: "clientConfigMerger.fixTheFileComments",
                defaultValue: "Fix the file (comments and trailing commas aren't allowed) or copy the snippet instead.")
        case .rootNotObject, .containerNotObject, .duplicateKey:
            String(
                localized: "clientConfigMerger.fixTheFileBy",
                defaultValue: "Fix the file by hand or copy the snippet instead.")
        }
    }
}

/// The outcome of a merge: the text to write and what was there before.
public struct ClientConfigMerge: Hashable, Sendable {
    /// The status before merging. `.configured` means `text` is the input, unchanged, and nothing needs writing.
    public var previousStatus: ClientConfigStatus
    public var text: String

    public var needsWrite: Bool { previousStatus != .configured }
}

/// Inserts or replaces one server entry in a client's JSON config (Claude Desktop, Cursor, Windsurf, VS Code),
/// for "Connect a client…" (MCP-14), which edits the file only after asking.
///
/// Trade-off: re-serializing with `JSONSerialization` would reorder keys and reformat the user's whole file, so
/// this edits the text instead. `JSONSerialization` (strict, no JSON5) only validates, then a small span scanner
/// finds the bytes to replace. Everything outside the one entry is kept byte for byte; the new entry is indented
/// like its neighbours. Comments and trailing commas are rejected, as the clients themselves reject them.
public enum ClientConfigMerger {
    /// Reports whether `text` already has `entry` under `containerKey.serverName`.
    public static func status(
        of text: String, serverName: String, entry: MCPConfigValue, containerKey: String = "mcpServers"
    ) throws(ClientConfigMergeError) -> ClientConfigStatus {
        let bytes = Array(text.utf8)
        guard let root = try parseRoot(bytes) else { return .notConfigured }
        guard let container = try member(containerKey, in: root, bytes: bytes) else { return .notConfigured }
        let servers = try object(container, key: containerKey, bytes: bytes)
        guard let existing = try member(serverName, in: servers, bytes: bytes) else { return .notConfigured }
        return decode(bytes[existing.valueStart..<existing.valueEnd]) == entry ? .configured : .needsUpdate
    }

    /// Returns `text` with `entry` at `containerKey.serverName`, adding the container if needed.
    ///
    /// When `serverName` is missing but an entry under one of `legacyNames` is this same server (it names every
    /// URL `entry` names), that entry is renamed and updated where it stands, so a client set up before the app was
    /// renamed doesn't end up with the server twice. An entry under a legacy name for another server is left alone.
    public static func merge(
        _ text: String, serverName: String, entry: MCPConfigValue, containerKey: String = "mcpServers",
        replacing legacyNames: [String] = []
    ) throws(ClientConfigMergeError) -> ClientConfigMerge {
        let bytes = Array(text.utf8)
        guard let root = try parseRoot(bytes) else {
            let document = MCPConfigValue.object([(containerKey, .object([(serverName, entry)]))])
            return ClientConfigMerge(previousStatus: .notConfigured, text: document.prettyJSON() + "\n")
        }
        let unit = indentUnit(of: root, bytes: bytes)
        guard let containerMember = try member(containerKey, in: root, bytes: bytes) else {
            let value = MCPConfigValue.object([(serverName, entry)])
            return ClientConfigMerge(
                previousStatus: .notConfigured,
                text: inserting(key: containerKey, value: value, into: root, bytes: bytes, unit: unit))
        }
        let servers = try object(containerMember, key: containerKey, bytes: bytes)
        guard let existing = try member(serverName, in: servers, bytes: bytes) else {
            if let legacy = try sameServer(legacyNames, as: entry, in: servers, bytes: bytes) {
                let rendered =
                    TextEscaping.jsonString(serverName) + ": "
                    + entry.prettyJSON(indent: lineIndent(at: legacy.keyStart, bytes: bytes), unit: unit)
                var out = bytes
                out.replaceSubrange(legacy.keyStart..<legacy.valueEnd, with: Array(rendered.utf8))
                return ClientConfigMerge(previousStatus: .needsUpdate, text: String(decoding: out, as: UTF8.self))
            }
            return ClientConfigMerge(
                previousStatus: .notConfigured,
                text: inserting(key: serverName, value: entry, into: servers, bytes: bytes, unit: unit))
        }
        if decode(bytes[existing.valueStart..<existing.valueEnd]) == entry {
            return ClientConfigMerge(previousStatus: .configured, text: text)
        }
        let rendered = entry.prettyJSON(indent: lineIndent(at: existing.keyStart, bytes: bytes), unit: unit)
        var out = bytes
        out.replaceSubrange(existing.valueStart..<existing.valueEnd, with: Array(rendered.utf8))
        return ClientConfigMerge(previousStatus: .needsUpdate, text: String(decoding: out, as: UTF8.self))
    }

    /// The entry under one of `names` that is the server `entry` describes: it names every URL `entry` names.
    private static func sameServer(
        _ names: [String], as entry: MCPConfigValue, in servers: ObjectSpan, bytes: [UInt8]
    ) throws(ClientConfigMergeError) -> Member? {
        let urls = entry.strings.filter { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        guard !urls.isEmpty else { return nil }
        for name in names {
            guard let candidate = try member(name, in: servers, bytes: bytes),
                let value = decode(bytes[candidate.valueStart..<candidate.valueEnd])
            else { continue }
            let strings = Set(value.strings)
            if urls.allSatisfy(strings.contains) { return candidate }
        }
        return nil
    }

    // MARK: - Editing

    private static func inserting(
        key: String, value: MCPConfigValue, into object: ObjectSpan, bytes: [UInt8], unit: String
    ) -> String {
        let objectIndent = lineIndent(at: object.open, bytes: bytes)
        var out = bytes
        guard let last = object.members.last else {
            let rendered = MCPConfigValue.object([(key, value)]).prettyJSON(indent: objectIndent, unit: unit)
            out.replaceSubrange(object.open...object.close, with: Array(rendered.utf8))
            return String(decoding: out, as: UTF8.self)
        }
        let first = object.members[0]
        let memberIndent =
            bytes[object.open..<first.keyStart].contains(newline)
            ? lineIndent(at: first.keyStart, bytes: bytes) : objectIndent + unit
        var insertion =
            ",\n" + memberIndent + TextEscaping.jsonString(key) + ": "
            + value.prettyJSON(indent: memberIndent, unit: unit)
        // A one-line object gets its closing brace on its own line, so the result stays readable.
        if !bytes[last.valueEnd..<object.close].contains(newline) { insertion += "\n" + objectIndent }
        out.insert(contentsOf: Array(insertion.utf8), at: last.valueEnd)
        return String(decoding: out, as: UTF8.self)
    }

    /// The indentation step used by the file: the root's first member indent, or two spaces.
    private static func indentUnit(of root: ObjectSpan, bytes: [UInt8]) -> String {
        guard let first = root.members.first, bytes[root.open..<first.keyStart].contains(newline) else { return "  " }
        let indent = lineIndent(at: first.keyStart, bytes: bytes)
        return indent.isEmpty ? "  " : indent
    }

    /// The leading whitespace of the line containing `position`.
    private static func lineIndent(at position: Int, bytes: [UInt8]) -> String {
        var start = position
        while start > 0, bytes[start - 1] != newline { start -= 1 }
        var end = start
        while end < bytes.count, bytes[end] == space || bytes[end] == tab { end += 1 }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private static func decode(_ bytes: ArraySlice<UInt8>) -> MCPConfigValue? {
        (try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed))
            .flatMap(MCPConfigValue.init(foundation:))
    }

    // MARK: - Scanning

    private struct Member {
        var key: String
        var keyStart: Int
        var valueStart: Int
        var valueEnd: Int
    }

    private struct ObjectSpan {
        var open: Int
        var close: Int
        var members: [Member]
    }

    private struct Malformed: Error {}

    private static let newline = UInt8(ascii: "\n")
    private static let space = UInt8(ascii: " ")
    private static let tab = UInt8(ascii: "\t")

    /// Validates the whole file, then returns the root object's span, or nil for an empty (whitespace-only) file.
    /// The span scanner checks structure (it's what finds trailing commas and comments); `JSONSerialization` then
    /// checks everything else (number and literal syntax, escapes, trailing garbage).
    private static func parseRoot(_ bytes: [UInt8]) throws(ClientConfigMergeError) -> ObjectSpan? {
        let start = skipWhitespace(bytes, 0)
        guard start < bytes.count else { return nil }
        let isValid = (try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed)) != nil
        guard bytes[start] == UInt8(ascii: "{") else { throw isValid ? .rootNotObject : .invalidJSON }
        let root = try scanObject(bytes, start)
        guard isValid else { throw .invalidJSON }
        return root
    }

    private static func object(_ member: Member, key: String, bytes: [UInt8]) throws(ClientConfigMergeError)
        -> ObjectSpan
    {
        guard bytes[member.valueStart] == UInt8(ascii: "{") else { throw .containerNotObject(key: key) }
        return try scanObject(bytes, member.valueStart)
    }

    private static func member(_ key: String, in object: ObjectSpan, bytes: [UInt8]) throws(ClientConfigMergeError)
        -> Member?
    {
        let matches = object.members.filter { $0.key == key }
        guard matches.count <= 1 else { throw .duplicateKey(key) }
        return matches.first
    }

    /// Any structural doubt means the file is not edited.
    private static func scanObject(_ bytes: [UInt8], _ open: Int) throws(ClientConfigMergeError) -> ObjectSpan {
        do { return try objectSpan(bytes, open) } catch { throw .invalidJSON }
    }

    private static func skipWhitespace(_ bytes: [UInt8], _ index: Int) -> Int {
        var index = index
        while index < bytes.count, [space, tab, newline, UInt8(ascii: "\r")].contains(bytes[index]) { index += 1 }
        return index
    }

    private static func objectSpan(_ bytes: [UInt8], _ open: Int) throws(Malformed) -> ObjectSpan {
        var members: [Member] = []
        var index = skipWhitespace(bytes, open + 1)
        while index < bytes.count, bytes[index] != UInt8(ascii: "}") {
            if !members.isEmpty {
                guard bytes[index] == UInt8(ascii: ",") else { throw Malformed() }
                index = skipWhitespace(bytes, index + 1)
            }
            let keyStart = index
            let keyEnd = try stringEnd(bytes, keyStart)
            let key = try decodeString(bytes[keyStart..<keyEnd])
            index = skipWhitespace(bytes, keyEnd)
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw Malformed() }
            let valueStart = skipWhitespace(bytes, index + 1)
            let valueEnd = try valueEnd(bytes, valueStart)
            members.append(Member(key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: valueEnd))
            index = skipWhitespace(bytes, valueEnd)
        }
        guard index < bytes.count else { throw Malformed() }
        return ObjectSpan(open: open, close: index, members: members)
    }

    private static func valueEnd(_ bytes: [UInt8], _ start: Int) throws(Malformed) -> Int {
        guard start < bytes.count else { throw Malformed() }
        switch bytes[start] {
        case UInt8(ascii: "{"):
            return try objectSpan(bytes, start).close + 1
        case UInt8(ascii: "["):
            var index = skipWhitespace(bytes, start + 1)
            var first = true
            while index < bytes.count, bytes[index] != UInt8(ascii: "]") {
                if !first {
                    guard bytes[index] == UInt8(ascii: ",") else { throw Malformed() }
                    index = skipWhitespace(bytes, index + 1)
                }
                first = false
                index = skipWhitespace(bytes, try valueEnd(bytes, index))
            }
            guard index < bytes.count else { throw Malformed() }
            return index + 1
        case UInt8(ascii: "\""):
            return try stringEnd(bytes, start)
        default:
            // Numbers and literals run until a delimiter.
            var index = start
            while index < bytes.count, !Array(",}] \t\r\n".utf8).contains(bytes[index]) { index += 1 }
            guard index > start else { throw Malformed() }
            return index
        }
    }

    /// The index just past the closing quote of the string starting at `start`.
    private static func stringEnd(_ bytes: [UInt8], _ start: Int) throws(Malformed) -> Int {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "\"") else { throw Malformed() }
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        throw Malformed()
    }

    private static func decodeString(_ literal: ArraySlice<UInt8>) throws(Malformed) -> String {
        guard
            let key = (try? JSONSerialization.jsonObject(with: Data(literal), options: .fragmentsAllowed)) as? String
        else { throw Malformed() }
        return key
    }
}

extension MCPConfigValue {
    /// Every string in the value, depth first.
    fileprivate var strings: [String] {
        switch self {
        case .string(let text): [text]
        case .integer: []
        case .array(let items): items.flatMap(\.strings)
        case .object(let members): members.flatMap(\.value.strings)
        }
    }
}
