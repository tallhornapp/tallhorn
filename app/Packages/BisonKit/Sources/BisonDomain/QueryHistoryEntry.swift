import Foundation

/// One executed query in a collection's history (QRY-04).
///
/// The query fields are kept exactly as the person typed them (shell syntax, not parsed BSON), so re-running or
/// copying an entry reproduces their text, comments and formatting. Empty means "not given".
public struct QueryHistoryEntry: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case find
        case aggregate
    }

    public var id: UUID
    public var connectionID: UUID
    public var namespace: MongoNamespace
    public var kind: Kind
    public var filter: String
    public var projection: String
    public var sort: String
    public var collation: String
    public var limit: String
    public var skip: String
    /// The aggregation pipeline text (`kind == .aggregate`).
    public var pipeline: String
    public var executedAt: Date
    public var duration: Duration?
    public var resultCount: Int?
    public var isPinned: Bool

    public init(
        id: UUID = UUID(), connectionID: UUID, namespace: MongoNamespace, kind: Kind, filter: String = "",
        projection: String = "", sort: String = "", collation: String = "", limit: String = "", skip: String = "",
        pipeline: String = "", executedAt: Date = Date(), duration: Duration? = nil, resultCount: Int? = nil,
        isPinned: Bool = false
    ) {
        self.id = id
        self.connectionID = connectionID
        self.namespace = namespace
        self.kind = kind
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.collation = collation
        self.limit = limit
        self.skip = skip
        self.pipeline = pipeline
        self.executedAt = executedAt
        self.duration = duration
        self.resultCount = resultCount
        self.isPinned = isPinned
    }

    /// A `find` as typed in the query bar.
    public static func find(
        connectionID: UUID, namespace: MongoNamespace, filter: String, projection: String = "", sort: String = "",
        collation: String = "", limit: String = "", skip: String = "", executedAt: Date = Date(),
        duration: Duration? = nil, resultCount: Int? = nil
    ) -> QueryHistoryEntry {
        QueryHistoryEntry(
            connectionID: connectionID, namespace: namespace, kind: .find, filter: filter, projection: projection,
            sort: sort, collation: collation, limit: limit, skip: skip, executedAt: executedAt, duration: duration,
            resultCount: resultCount)
    }

    /// An aggregation as typed in the pipeline editor.
    public static func aggregate(
        connectionID: UUID, namespace: MongoNamespace, pipeline: String, collation: String = "",
        executedAt: Date = Date(), duration: Duration? = nil, resultCount: Int? = nil
    ) -> QueryHistoryEntry {
        QueryHistoryEntry(
            connectionID: connectionID, namespace: namespace, kind: .aggregate, collation: collation,
            pipeline: pipeline, executedAt: executedAt, duration: duration, resultCount: resultCount)
    }

    /// Identifies "the same query" regardless of formatting, so running it again updates the latest entry
    /// instead of adding a duplicate. Whitespace outside string literals is ignored (except where it separates
    /// two words), and an empty document (`{}`, `[]`) counts as not given.
    public var fingerprint: String {
        let parts: [String] =
            switch kind {
            case .find: [filter, projection, sort, collation, limit, skip]
            case .aggregate: [pipeline, collation]
            }
        return ([kind.rawValue] + parts.map(Self.normalized)).joined(separator: "\u{1F}")
    }

    /// Strips insignificant whitespace, keeping quoted text (`"…"`, `'…'`, `` `…` ``) byte for byte.
    static func normalized(_ text: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        var pendingSpace = false
        for character in text {
            if let open = quote {
                result.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == open {
                    quote = nil
                }
                continue
            }
            if character.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace, let last = result.last, isWordCharacter(last), isWordCharacter(character) {
                result.append(" ")
            }
            pendingSpace = false
            if character == "\"" || character == "'" || character == "`" { quote = character }
            result.append(character)
        }
        return result == "{}" || result == "[]" ? "" : result
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }
}
