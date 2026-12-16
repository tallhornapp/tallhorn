import BSONCore
import Foundation

/// Why a `tallhorn://` link was refused. Messages never echo parameter values: links come from agent output and are
/// untrusted.
public enum BisonURLError: Error, Hashable, Sendable {
    case unsupportedScheme
    case unknownAction
    case malformed
    case missingParameter(String)
    case duplicateParameter(String)
    case invalidConnectionID
    case invalidTabID
    case invalidName(String)
    case invalidNumber(String)
    case invalidText(String)
    case textTooLong(String, limit: Int)

    public var message: String {
        switch self {
        case .unsupportedScheme:
            String(localized: "bisonURL.thisIsntABison", defaultValue: "This isn't a Tallhorn link.")
        case .unknownAction:
            String(
                localized: "bisonURL.bisonDoesntKnowWhat",
                defaultValue: "Tallhorn doesn't know what to do with this link."
            )
        case .malformed: String(localized: "bisonURL.theLinkIsMalformed", defaultValue: "The link is malformed.")
        case .missingParameter(let name):
            String(localized: "bisonURL.theLinkIsMissing", defaultValue: "The link is missing “\(name)”.")
        case .duplicateParameter(let name):
            String(localized: "bisonURL.theLinkSetsMore", defaultValue: "The link sets “\(name)” more than once.")
        case .invalidConnectionID:
            String(localized: "bisonURL.theLinksConnectionId", defaultValue: "The link's connection ID isn't valid.")
        case .invalidTabID: String(localized: "bisonURL.theLinksTabId", defaultValue: "The link's tab ID isn't valid.")
        case .invalidName(let name):
            String(localized: "bisonURL.theLinksIsntA", defaultValue: "The link's “\(name)” isn't a valid name.")
        case .invalidNumber(let name):
            String(localized: "bisonURL.theLinksMustBe", defaultValue: "The link's “\(name)” must be a whole number.")
        case .invalidText(let name):
            String(
                localized: "bisonURL.theLinksContainsCharacters",
                defaultValue: "The link's “\(name)” contains characters Tallhorn doesn't accept.")
        case .textTooLong(let name, let limit):
            String(
                localized: "bisonURL.theLinksIsLonger",
                defaultValue: "The link's “\(name)” is longer than \(limit / 1024) KB.")
        }
    }

    public var recoverySuggestion: String {
        String(
            localized: "bisonURL.askTheAgentFor",
            defaultValue: "Ask the agent for a new link, or open the collection in Tallhorn yourself.")
    }
}

/// A connection, and optionally a database and collection inside it.
public struct BisonLocation: Hashable, Sendable {
    public let connectionID: UUID
    public let database: String?
    public let collection: String?

    public init(connectionID: UUID, database: String? = nil, collection: String? = nil) throws(BisonURLError) {
        if let database { try BisonURL.validateDatabase(database) }
        if let collection {
            guard database != nil else { throw .missingParameter(BisonURL.Parameter.database) }
            try BisonURL.validateCollection(collection)
        }
        self.connectionID = connectionID
        self.database = database
        self.collection = collection
    }
}

/// A collection in a connection.
public struct BisonNamespace: Hashable, Sendable {
    public let connectionID: UUID
    public let database: String
    public let collection: String

    public init(connectionID: UUID, database: String, collection: String) throws(BisonURLError) {
        try BisonURL.validateDatabase(database)
        try BisonURL.validateCollection(collection)
        self.connectionID = connectionID
        self.database = database
        self.collection = collection
    }
}

/// Query bar text to show in a new tab. It is text only: there is no way to run it from here. The app shows it,
/// asks for confirmation, and only the user's Run (⌘R) executes it (MCP-15).
public struct QueryPrefill: Hashable, Sendable {
    public let namespace: BisonNamespace
    public let draft: QueryDraft

    public init(namespace: BisonNamespace, draft: QueryDraft) throws(BisonURLError) {
        for field in QueryField.allCases where !draft[field].isEmpty {
            if field.isDocument {
                try BisonURL.validateText(draft[field], parameter: field.rawValue)
            } else {
                try BisonURL.validateCount(draft[field], parameter: field.rawValue)
            }
        }
        self.namespace = namespace
        self.draft = draft
    }

    /// True when a field would run JavaScript on the server, so the confirmation can say so.
    public var mentionsServerSideJavaScript: Bool {
        QueryField.allCases.contains { field in
            field.isDocument && BisonURL.runsServerSideJavaScript(document: draft[field])
        }
    }
}

/// Aggregation pipeline text to show in a new pipeline tab. Text only, never run from a link (MCP-15).
public struct PipelinePrefill: Hashable, Sendable {
    public let namespace: BisonNamespace
    public let pipeline: String

    public init(namespace: BisonNamespace, pipeline: String) throws(BisonURLError) {
        guard !pipeline.isEmpty else { throw .missingParameter(BisonURL.Parameter.pipeline) }
        try BisonURL.validateText(pipeline, parameter: BisonURL.Parameter.pipeline)
        self.namespace = namespace
        self.pipeline = pipeline
    }

    public var mentionsServerSideJavaScript: Bool { BisonURL.runsServerSideJavaScript(pipeline: pipeline) }
}

/// A parsed `tallhorn://` deeplink (the 1.x `bison://` still parses) (MCP-15).
///
/// ```
/// tallhorn://open?connection=<uuid>[&db=<name>[&coll=<name>]]
/// tallhorn://query?connection=<uuid>&db=<name>&coll=<name>[&filter=…&projection=…&sort=…&collation=…&limit=…&skip=…]
/// tallhorn://pipeline?connection=<uuid>&db=<name>&coll=<name>&pipeline=<text>
/// tallhorn://tab/<uuid>
/// ```
///
/// Parsing is strict about what it uses: unknown hosts, malformed or repeated parameters, bad UUIDs, invalid
/// namespace names and oversized text are refused. Unknown parameters are ignored so newer links still open in
/// older builds. In queries `+` decodes as a space (form encoding); `url` always writes `%20` and `%2B`, so a
/// built link round-trips exactly. The query and pipeline cases are prefills by construction: nothing in them runs.
public enum BisonURL: Hashable, Sendable {
    case open(BisonLocation)
    case prefillQuery(QueryPrefill)
    case prefillPipeline(PipelinePrefill)
    case focusTab(UUID)

    public static let scheme = "tallhorn"
    /// Schemes from before the app was renamed (Bison, 1.x). Links agents or people saved then still open.
    public static let legacySchemes: Set<String> = ["bison"]
    /// Maximum UTF-8 bytes for one text parameter (filter, pipeline, …).
    public static let maxTextBytes = 16 * 1024
    /// Links longer than this are refused before parsing.
    public static let maxURLLength = 128 * 1024

    package enum Parameter {
        static let connection = "connection"
        static let database = "db"
        static let collection = "coll"
        static let pipeline = "pipeline"
    }

    public init(url: URL) throws(BisonURLError) {
        try self.init(string: url.absoluteString)
    }

    public init(string: String) throws(BisonURLError) {
        guard string.utf8.count <= Self.maxURLLength, Self.isStrictlyEncoded(string) else { throw .malformed }
        guard let components = URLComponents(string: string) else { throw .malformed }
        guard let scheme = components.scheme?.lowercased(), scheme == Self.scheme || Self.legacySchemes.contains(scheme)
        else { throw .unsupportedScheme }
        guard components.user == nil, components.password == nil, components.port == nil,
            components.fragment == nil, let host = components.host?.lowercased()
        else { throw .malformed }
        let path = components.percentEncodedPath
        let query = try Self.parameters(components.percentEncodedQuery)

        if host == "tab" {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].isEmpty else { throw .malformed }
            guard let id = UUID(uuidString: String(parts[1])) else { throw .invalidTabID }
            self = .focusTab(id)
            return
        }
        guard path.isEmpty || path == "/" else { throw .malformed }
        switch host {
        case "open":
            self = .open(
                try BisonLocation(
                    connectionID: try Self.connectionID(query), database: query[Parameter.database],
                    collection: query[Parameter.collection]))
        case "query":
            var draft = QueryDraft()
            for field in QueryField.allCases { draft[field] = query[field.rawValue] ?? "" }
            self = .prefillQuery(try QueryPrefill(namespace: try Self.namespace(query), draft: draft))
        case "pipeline":
            guard let pipeline = query[Parameter.pipeline] else { throw .missingParameter(Parameter.pipeline) }
            self = .prefillPipeline(try PipelinePrefill(namespace: try Self.namespace(query), pipeline: pipeline))
        default:
            throw .unknownAction
        }
    }

    /// The canonical link. Parsing it gives back an equal value.
    public var absoluteString: String {
        switch self {
        case .focusTab(let id):
            return "tallhorn://tab/" + id.uuidString.lowercased()
        case .open(let location):
            var items = [(Parameter.connection, location.connectionID.uuidString.lowercased())]
            if let database = location.database { items.append((Parameter.database, database)) }
            if let collection = location.collection { items.append((Parameter.collection, collection)) }
            return Self.link("open", items)
        case .prefillQuery(let prefill):
            let fields = QueryField.allCases.filter { !prefill.draft[$0].isEmpty }.map {
                ($0.rawValue, prefill.draft[$0])
            }
            return Self.link("query", Self.items(prefill.namespace) + fields)
        case .prefillPipeline(let prefill):
            return Self.link("pipeline", Self.items(prefill.namespace) + [(Parameter.pipeline, prefill.pipeline)])
        }
    }

    public var url: URL {
        // Every character outside the unreserved set is percent-encoded, so the string is always a valid URL.
        guard let url = URL(string: absoluteString) else { preconditionFailure("canonical tallhorn:// link") }
        return url
    }

    // MARK: - Building

    private static func items(_ namespace: BisonNamespace) -> [(String, String)] {
        [
            (Parameter.connection, namespace.connectionID.uuidString.lowercased()),
            (Parameter.database, namespace.database), (Parameter.collection, namespace.collection),
        ]
    }

    private static func link(_ action: String, _ items: [(String, String)]) -> String {
        "tallhorn://" + action + "?"
            + items.map { TextEscaping.percentEncoded($0) + "=" + TextEscaping.percentEncoded($1) }
            .joined(separator: "&")
    }

    // MARK: - Parsing

    private static func parameters(_ query: String?) throws(BisonURLError) -> [String: String] {
        var result: [String: String] = [:]
        guard let query, !query.isEmpty else { return result }
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let name = decode(parts[0]), let value = decode(parts[1]) else {
                throw .malformed
            }
            guard result[name] == nil else { throw .duplicateParameter(name) }
            result[name] = value
        }
        return result
    }

    /// Only RFC 3986 characters, and every `%` starts a two-digit escape. `URLComponents` would otherwise quietly
    /// re-encode a stray `%` or space, and a link that means something other than what it says is refused instead.
    private static func isStrictlyEncoded(_ string: String) -> Bool {
        let allowed = "-._~:/?#[]@!$&'()*+,;=".unicodeScalars
        let scalars = Array(string.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            if scalar == "%" {
                guard index + 2 < scalars.count, scalars[index + 1].properties.isASCIIHexDigit,
                    scalars[index + 2].properties.isASCIIHexDigit
                else { return false }
            } else if !TextEscaping.isASCIIAlphanumeric(scalar) && !allowed.contains(scalar) {
                return false
            }
        }
        return true
    }

    /// Form decoding: `+` is a space, then `%XX` sequences must form valid UTF-8.
    private static func decode(_ text: Substring) -> String? {
        text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    private static func connectionID(_ query: [String: String]) throws(BisonURLError) -> UUID {
        guard let text = query[Parameter.connection] else { throw .missingParameter(Parameter.connection) }
        guard let id = UUID(uuidString: text) else { throw .invalidConnectionID }
        return id
    }

    private static func namespace(_ query: [String: String]) throws(BisonURLError) -> BisonNamespace {
        let id = try connectionID(query)
        guard let database = query[Parameter.database] else { throw .missingParameter(Parameter.database) }
        guard let collection = query[Parameter.collection] else { throw .missingParameter(Parameter.collection) }
        return try BisonNamespace(connectionID: id, database: database, collection: collection)
    }

    // MARK: - Validation

    /// MongoDB database names: 1–63 bytes (64 including the terminator), none of `/\. "$` or NUL.
    static func validateDatabase(_ name: String) throws(BisonURLError) {
        guard (1...63).contains(name.utf8.count),
            !name.unicodeScalars.contains(where: { "/\\. \"$\0".unicodeScalars.contains($0) })
        else { throw .invalidName(Parameter.database) }
        try rejectControls(name, parameter: Parameter.database, allowingNewlines: false)
    }

    /// Collection names: 1–255 bytes, no `$` or NUL, not starting with a dot.
    static func validateCollection(_ name: String) throws(BisonURLError) {
        guard (1...255).contains(name.utf8.count), !name.contains("$"), !name.hasPrefix(".")
        else { throw .invalidName(Parameter.collection) }
        try rejectControls(name, parameter: Parameter.collection, allowingNewlines: false)
    }

    static func validateText(_ text: String, parameter: String) throws(BisonURLError) {
        guard text.utf8.count <= maxTextBytes else { throw .textTooLong(parameter, limit: maxTextBytes) }
        try rejectControls(text, parameter: parameter, allowingNewlines: true)
    }

    /// Limit and skip: 1–10 ASCII digits.
    static func validateCount(_ text: String, parameter: String) throws(BisonURLError) {
        guard (1...10).contains(text.count), text.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) })
        else { throw .invalidNumber(parameter) }
    }

    /// Control characters (except tab and newlines in text) and bidi overrides, which could make the confirmation
    /// show something other than what would be run.
    private static func rejectControls(_ text: String, parameter: String, allowingNewlines: Bool)
        throws(BisonURLError)
    {
        for scalar in text.unicodeScalars {
            if allowingNewlines, scalar == "\n" || scalar == "\r" || scalar == "\t" { continue }
            // Format characters (bidi marks and overrides, zero-width spaces, BOM…) can hide or reorder text in the
            // confirmation. Only the joiners that emoji sequences need are allowed.
            let isInvisible =
                scalar.properties.generalCategory == .format && scalar.value != 0x200C && scalar.value != 0x200D
            if scalar.properties.generalCategory == .control || isInvisible {
                throw parameter == Parameter.database || parameter == Parameter.collection
                    ? .invalidName(parameter) : .invalidText(parameter)
            }
        }
    }

    /// Whether query-bar text would run JavaScript on the server: parsed as the query bar parses it, then checked for
    /// `$where`, `$function` and `$accumulator` keys at any depth, so a key escaped in the text (`"$w\here"`,
    /// `"$\x66unction"`) is found by what it means. Text that doesn't parse falls back to the text check.
    package static func runsServerSideJavaScript(document text: String) -> Bool {
        guard let document = try? ShellParser().parseDocument(text) else { return mentionsServerSideJavaScript(text) }
        return !SafetyValidator.forbiddenOperatorPaths(in: .document(document)).isEmpty
    }

    /// The same for pipeline text, parsed as the aggregation editor parses it. Commented-out stages count too: the
    /// user can turn them on.
    package static func runsServerSideJavaScript(pipeline text: String) -> Bool {
        guard let draft = try? PipelineDraft(rawText: text) else { return mentionsServerSideJavaScript(text) }
        for stage in draft.stages {
            guard case .success(let document) = PipelineDraft.compile(stage) else {
                return mentionsServerSideJavaScript(text)
            }
            if !SafetyValidator.forbiddenOperatorPaths(in: .document(document)).isEmpty { return true }
        }
        return false
    }

    /// Matches the operators however the `$` is written (`$`, `\u0024`, `\x24`, `\u{24}`) and in any case, so an
    /// escaped key can't skip the warning. It errs towards warning; it's the fallback for text that doesn't parse.
    package static func mentionsServerSideJavaScript(_ text: String) -> Bool {
        var normalized = text.lowercased()
        for escape in ["\\u0024", "\\x24", "\\u{24}", "\\$"] { normalized = normalized.replacing(escape, with: "$") }
        return ["$where", "$function", "$accumulator"].contains { normalized.contains($0) }
    }
}
