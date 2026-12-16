import BSONCore
import Foundation

/// A query bar field (QRY-01).
public enum QueryField: String, CaseIterable, Sendable, Hashable, Codable {
    case filter, projection, sort, collation, limit, skip

    public var title: String {
        switch self {
        case .filter: String(localized: "queryDraft.filter", defaultValue: "Filter")
        case .projection: String(localized: "queryDraft.project", defaultValue: "Project")
        case .sort: String(localized: "queryDraft.sort", defaultValue: "Sort")
        case .collation: String(localized: "common.collation", defaultValue: "Collation")
        case .limit: String(localized: "queryDraft.limit", defaultValue: "Limit")
        case .skip: String(localized: "queryDraft.skip", defaultValue: "Skip")
        }
    }

    /// Fields that hold a document (the others are numbers).
    public var isDocument: Bool { self != .limit && self != .skip }
}

/// The query bar's text, exactly as typed (persisted with tabs and history; results never are).
public struct QueryDraft: Hashable, Sendable, Codable {
    public var filter = ""
    public var projection = ""
    public var sort = ""
    public var collation = ""
    public var limit = ""
    public var skip = ""

    public init(
        filter: String = "", projection: String = "", sort: String = "", collation: String = "", limit: String = "",
        skip: String = ""
    ) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.collation = collation
        self.limit = limit
        self.skip = skip
    }

    public subscript(field: QueryField) -> String {
        get {
            switch field {
            case .filter: filter
            case .projection: projection
            case .sort: sort
            case .collation: collation
            case .limit: limit
            case .skip: skip
            }
        }
        set {
            switch field {
            case .filter: filter = newValue
            case .projection: projection = newValue
            case .sort: sort = newValue
            case .collation: collation = newValue
            case .limit: limit = newValue
            case .skip: skip = newValue
            }
        }
    }

    /// True when nothing is typed anywhere.
    public var isEmpty: Bool {
        QueryField.allCases.allSatisfy { self[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Stored as a tab's `queryText` dictionary.
    public var textByField: [String: String] {
        Dictionary(
            uniqueKeysWithValues: QueryField.allCases.compactMap { field in
                self[field].isEmpty ? nil : (field.rawValue, self[field])
            })
    }

    public init(textByField: [String: String]) {
        self.init()
        for field in QueryField.allCases { self[field] = textByField[field.rawValue] ?? "" }
    }
}

/// Why a field doesn't parse, with the UTF-16 range to underline (QRY-02).
public struct QueryFieldError: Hashable, Sendable {
    public var field: QueryField
    public var message: String
    public var range: Range<Int>

    public init(field: QueryField, message: String, range: Range<Int>) {
        self.field = field
        self.message = message
        self.range = range
    }

    /// Where the error starts in `text` (the field's text; `range` is in UTF-16 offsets), as people count: 1-based
    /// line and column in characters.
    public func position(in text: String) -> (line: Int, column: Int) {
        var line = 1
        var column = 1
        var offset = 0
        for character in text {
            guard offset < range.lowerBound else { break }
            offset += character.utf16.count
            if character.isNewline {
                line += 1
                column = 1
            } else {
                column += 1
            }
        }
        return (line, column)
    }
}

/// Every field error from one compile.
public struct QueryCompileFailure: Error, Hashable, Sendable {
    public var errors: [QueryFieldError]
}

/// A parsed query bar.
public struct CompiledQuery: Hashable, Sendable {
    public var filter: BSONDocument
    public var projection: BSONDocument?
    public var sort: BSONDocument?
    public var collation: BSONDocument?
    /// Cap on the total number of documents across pages; nil = no cap.
    public var limit: Int?
    /// Documents to skip before the first page.
    public var skip: Int

    public init(
        filter: BSONDocument = [:], projection: BSONDocument? = nil, sort: BSONDocument? = nil,
        collation: BSONDocument? = nil, limit: Int? = nil, skip: Int = 0
    ) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.collation = collation
        self.limit = limit
        self.skip = skip
    }

    /// Keyset paging (DOC-04) works when results are ordered by `_id` alone: `nil` (natural order) doesn't qualify.
    /// Returns the direction (1 or -1) when it applies.
    public var keysetDirection: Int? {
        guard let sort, sort.count == 1, let first = sort.first(where: { _ in true }), first.key == "_id" else {
            return nil
        }
        switch first.value {
        case .int32(1), .int64(1), .double(1): return 1
        case .int32(-1), .int64(-1), .double(-1): return -1
        default: return nil
        }
    }
}

/// Parses the query bar (QRY-01) into a `CompiledQuery`, collecting every field's error at once.
public enum QueryCompiler {
    public static func compile(_ draft: QueryDraft, parser: ShellParser = ShellParser())
        -> Result<CompiledQuery, QueryCompileFailure>
    {
        var errors: [QueryFieldError] = []
        var query = CompiledQuery()

        func document(_ field: QueryField) -> BSONDocument? {
            let text = draft[field]
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            do {
                let parsed = try parser.parseDocument(text)
                return parsed.isEmpty ? nil : parsed
            } catch {
                errors.append(QueryFieldError(field: field, message: error.message, range: error.range))
                return nil
            }
        }

        func number(_ field: QueryField) -> Int? {
            let text = draft[field].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            guard let value = Int(text.replacingOccurrences(of: "_", with: "")), value >= 0 else {
                let start = draft[field].utf16.count - draft[field].drop { $0.isWhitespace }.utf16.count
                errors.append(
                    QueryFieldError(
                        field: field,
                        message: String(
                            localized: "queryDraft.enterAWholeNumber", defaultValue: "Enter a whole number, 0 or more."),
                        range: start..<(start + text.utf16.count)))
                return nil
            }
            return value
        }

        query.filter = document(.filter) ?? [:]
        query.projection = document(.projection)
        query.sort = document(.sort)
        query.collation = document(.collation)
        let limit = number(.limit)
        query.limit = limit == 0 ? nil : limit  // 0 means "no limit", as in MongoDB
        query.skip = number(.skip) ?? 0
        return errors.isEmpty ? .success(query) : .failure(QueryCompileFailure(errors: errors))
    }
}
