import BSONCore

/// `database.collection`.
public struct MongoNamespace: Hashable, Sendable, CustomStringConvertible {
    public var database: String
    public var collection: String

    public init(database: String, collection: String) {
        self.database = database
        self.collection = collection
    }

    public var description: String { "\(database).\(collection)" }
}

/// A `find` as the documents view issues it (DOC-01/04, QRY-01).
public struct FindQuery: Hashable, Sendable {
    public var filter: BSONDocument
    public var projection: BSONDocument?
    public var sort: BSONDocument?
    public var collation: BSONDocument?
    public var skip: Int
    public var limit: Int
    /// Server-side time limit (DOC-09: 60 s by default, configurable).
    public var maxTimeMS: Int32
    /// Stop reading once the documents read so far reach this many BSON bytes (the document that crosses it is
    /// kept, and the page then reports `hasMore`); nil = no budget. Bounds what an agent's find buffers, as
    /// `AggregateOptions.maxBytes` does for pipelines.
    public var maxBytes: Int?

    public static let defaultMaxTimeMS: Int32 = 60_000

    public init(
        filter: BSONDocument = [:], projection: BSONDocument? = nil, sort: BSONDocument? = nil,
        collation: BSONDocument? = nil, skip: Int = 0, limit: Int = 50, maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS,
        maxBytes: Int? = nil
    ) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.collation = collation
        self.skip = skip
        self.limit = limit
        self.maxTimeMS = maxTimeMS
        self.maxBytes = maxBytes
    }

    /// Whether every document this query returns carries its own stored `_id`, so a write by that `_id` reaches the
    /// same document: the projection leaves `_id` alone (doesn't name it, or includes it with a plain flag). A
    /// projection that leaves it out (`_id: 0`), computes it (`_id: "$ref"`, `_id: { $literal: 7 }`) or keeps part of
    /// it (`"_id.a": 1`) returns a value that may be another document's `_id`, or none.
    public var returnsStoredIDs: Bool { Self.projectionKeepsStoredID(projection) }

    public static func projectionKeepsStoredID(_ projection: BSONDocument?) -> Bool {
        guard let projection else { return true }
        guard !projection.keys.contains(where: { $0.hasPrefix("_id.") }) else { return false }
        switch projection["_id"] {
        case nil: return true
        case .bool(let include)?: return include
        case .int32(let number)?: return number != 0
        case .int64(let number)?: return number != 0
        case .double(let number)?: return number != 0
        default: return false
        }
    }
}

/// One page of results. Clients fetch `limit + 1` documents so `hasMore` is known without counting; a page cut short
/// by `FindQuery.maxBytes` also reports `hasMore`.
public struct DocumentPage: Sendable, Hashable {
    public var documents: [BSONDocument]
    public var skip: Int
    public var hasMore: Bool
    public var duration: Duration

    public init(documents: [BSONDocument], skip: Int, hasMore: Bool, duration: Duration = .zero) {
        self.documents = documents
        self.skip = skip
        self.hasMore = hasMore
        self.duration = duration
    }

    /// 1-based range of documents on this page, e.g. 51…100; nil for an empty page.
    public var range: ClosedRange<Int>? {
        documents.isEmpty ? nil : (skip + 1)...(skip + documents.count)
    }
}
