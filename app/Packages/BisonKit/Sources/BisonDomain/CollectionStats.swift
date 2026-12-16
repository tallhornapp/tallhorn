import BSONCore
import Foundation
import SuiteCore

/// What `listCollections` says about a collection beyond its name and type (UI-08): the options that change how
/// it behaves, shown as badges in the database overview.
public struct CollectionProperties: Hashable, Sendable {
    /// The source collection of a view.
    public var viewOn: String?
    /// The time field of a time-series collection.
    public var timeField: String?
    public var isCapped = false
    /// A capped collection's size limit in bytes and document limit.
    public var cappedSize: Int64?
    public var cappedMax: Int64?
    public var isClustered = false
    /// Has a non-empty validator; `validationLevel` is "strict" (the default), "moderate" or "off".
    public var hasValidator = false
    public var validationLevel: String?
    /// The default collation's locale, when not "simple".
    public var collationLocale: String?
    /// Automatic removal after this many seconds (clustered and time-series collections).
    public var expireAfterSeconds: Int64?
    public var recordsChangeStreamImages = false
    /// Queryable Encryption (`encryptedFields`).
    public var isEncrypted = false
    /// `info.readOnly`: the server won't write to it (for example during an upgrade or on a secondary-only view).
    public var isReadOnly = false

    public init() {}

    /// Parses a `listCollections` entry's `options` and `info`.
    public init(listCollectionsEntry entry: BSONDocument) {
        let options = entry["options"]?.asDocument ?? [:]
        viewOn = options["viewOn"]?.asString
        timeField = options[path: "timeseries.timeField"]?.asString
        isCapped = options["capped"] == .bool(true)
        if isCapped {
            cappedSize = ExplainSummarizer.integer(options["size"])
            cappedMax = ExplainSummarizer.integer(options["max"]).flatMap { $0 > 0 ? $0 : nil }
        }
        isClustered = options["clusteredIndex"].map { $0 != BSONValue.bool(false) } ?? false
        if let validator = options["validator"]?.asDocument, !validator.isEmpty {
            hasValidator = options["validationLevel"]?.asString != "off"
            validationLevel = options["validationLevel"]?.asString
        }
        if let locale = options[path: "collation.locale"]?.asString, locale != "simple" { collationLocale = locale }
        expireAfterSeconds = ExplainSummarizer.integer(options["expireAfterSeconds"])
        recordsChangeStreamImages = options[path: "changeStreamPreAndPostImages.enabled"] == .bool(true)
        isEncrypted = options["encryptedFields"]?.asDocument != nil
        isReadOnly = entry[path: "info.readOnly"] == .bool(true)
    }

    /// Short labels for the overview's Properties column, most important first.
    public var badges: [CollectionBadge] {
        var badges: [CollectionBadge] = []
        if let viewOn { badges.append(.view(on: viewOn)) }
        if timeField != nil { badges.append(.timeseries(timeField: timeField)) }
        if isCapped { badges.append(.capped(size: cappedSize, max: cappedMax)) }
        if isClustered { badges.append(.clustered) }
        if let expireAfterSeconds { badges.append(.expires(afterSeconds: expireAfterSeconds)) }
        if hasValidator { badges.append(.validated(level: validationLevel ?? "strict")) }
        if isEncrypted { badges.append(.encrypted) }
        if let collationLocale { badges.append(.collation(locale: collationLocale)) }
        if recordsChangeStreamImages { badges.append(.changeStreamImages) }
        if isReadOnly { badges.append(.readOnly) }
        return badges
    }
}

/// One badge in the database overview, with a short title and a longer explanation for its tooltip.
public enum CollectionBadge: Hashable, Sendable {
    case view(on: String)
    case timeseries(timeField: String?)
    case capped(size: Int64?, max: Int64?)
    case clustered
    case expires(afterSeconds: Int64)
    case validated(level: String)
    case encrypted
    case collation(locale: String)
    case changeStreamImages
    case readOnly
    /// Stats came from more than one shard.
    case sharded(shards: Int)
    /// A TTL index (the usual way documents expire): the shortest one's seconds.
    case ttlIndex(afterSeconds: Int64)

    public var title: String {
        switch self {
        case .view: String(localized: "collectionStats.view", defaultValue: "View")
        case .timeseries: String(localized: "collectionStats.timeSeries", defaultValue: "Time Series")
        case .capped: String(localized: "collectionStats.capped", defaultValue: "Capped")
        case .clustered: String(localized: "collectionStats.clustered", defaultValue: "Clustered")
        case .expires: String(localized: "collectionStats.ttl", defaultValue: "TTL")
        case .validated: String(localized: "collectionStats.validation", defaultValue: "Validation")
        case .encrypted: String(localized: "collectionStats.encrypted", defaultValue: "Encrypted")
        case .collation(let locale):
            String(localized: "collectionStats.collation", defaultValue: "Collation: \(locale)")
        case .changeStreamImages: String(localized: "collectionStats.prePostImages", defaultValue: "Pre/Post Images")
        case .readOnly: String(localized: "collectionStats.readOnly", defaultValue: "Read-Only")
        case .sharded: String(localized: "collectionStats.sharded", defaultValue: "Sharded")
        case .ttlIndex: String(localized: "collectionStats.ttl", defaultValue: "TTL")
        }
    }

    public var detail: String {
        switch self {
        case .view(let source):
            String(localized: "collectionStats.aReadOnlyView", defaultValue: "A read-only view on “\(source)”.")
        case .timeseries(let field?):
            String(
                localized: "collectionStats.timeSeriesDetailKeyedBy",
                defaultValue: "A time-series collection keyed by “\(field)”.")
        case .timeseries(nil):
            String(localized: "collectionStats.timeSeriesDetail", defaultValue: "A time-series collection.")
        case .capped(let size, let max):
            switch (size, max) {
            case (let size?, let max?):
                String(
                    localized:
                        "collectionStats.keepsAtMostAnd",
                    defaultValue:
                        "Keeps at most \(ByteFormat.string(size)) and \(max) documents, removing the oldest first.")
            case (let size?, nil):
                String(
                    localized: "collectionStats.keepsAtMostRemoving",
                    defaultValue: "Keeps at most \(ByteFormat.string(size)), removing the oldest first.")
            default:
                String(
                    localized: "collectionStats.aFixedSizeCollection",
                    defaultValue: "A fixed-size collection that removes the oldest documents first.")
            }
        case .clustered:
            String(
                localized: "collectionStats.documentsAreStoredIn",
                defaultValue: "Documents are stored in _id order (a clustered index).")
        case .expires(let seconds):
            String(
                AttributedString(
                    localized: "collectionStats.documentsExpireSecondsAfter",
                    defaultValue: "Documents expire ^[\(seconds) second](inflect: true) after their time field."
                ).characters)
        case .validated(let level):
            String(
                localized: "collectionStats.writesAreCheckedAgainst",
                defaultValue: "Writes are checked against a schema validator (level \(level)).")
        case .encrypted:
            String(
                localized: "collectionStats.someFieldsUseQueryable",
                defaultValue: "Some fields use Queryable Encryption.")
        case .collation(let locale):
            String(
                localized: "collectionStats.stringsCompareAndSort",
                defaultValue: "Strings compare and sort using the “\(locale)” collation.")
        case .changeStreamImages:
            String(
                localized: "collectionStats.changeStreamsRecordDocuments",
                defaultValue: "Change streams record documents before and after each change.")
        case .readOnly:
            String(
                localized: "collectionStats.theServerReportsThis",
                defaultValue: "The server reports this collection as read-only.")
        case .sharded(let shards) where shards > 1:
            String(
                localized: "collectionStats.distributedAcrossShards",
                defaultValue: "Distributed across \(shards) shards.")
        case .sharded(1):
            String(
                localized: "collectionStats.shardedOneShard",
                defaultValue: "Sharded. Its data is on one shard so far: the balancer moves chunks later.")
        case .sharded:
            // Sharded by the catalog, with no statistics to say where its data is.
            String(localized: "collectionStats.shardedUnknown", defaultValue: "A sharded collection.")
        case .ttlIndex(let seconds):
            String(
                AttributedString(
                    localized: "collectionStats.ttlIndex",
                    defaultValue:
                        "A TTL index deletes each document ^[\(seconds) second](inflect: true) after the date in its indexed field."
                ).characters)
        }
    }
}

/// A collection's size and index statistics (UI-08), summed across shards. Nil fields weren't reported.
public struct CollectionStats: Hashable, Sendable {
    public var count: Int64?
    /// Uncompressed size of the documents.
    public var dataSize: Int64?
    /// Space allocated on disk for the documents (compressed), including free space.
    public var storageSize: Int64?
    /// Reusable space inside `storageSize` (MongoDB 4.4+).
    public var freeStorageSize: Int64?
    public var indexCount: Int64?
    public var indexSize: Int64?
    /// How many shards reported (1 on a replica set or standalone).
    public var shards: Int

    public init(
        count: Int64? = nil, dataSize: Int64? = nil, storageSize: Int64? = nil, freeStorageSize: Int64? = nil,
        indexCount: Int64? = nil, indexSize: Int64? = nil, shards: Int = 1
    ) {
        self.count = count
        self.dataSize = dataSize
        self.storageSize = storageSize
        self.freeStorageSize = freeStorageSize
        self.indexCount = indexCount
        self.indexSize = indexSize
        self.shards = shards
    }

    /// Average uncompressed document size, recomputed from the totals (per-shard averages don't add up).
    public var averageDocumentSize: Int64? {
        guard let count, count > 0, let dataSize else { return nil }
        return dataSize / count
    }

    /// Asks for just the numbers `init(collStatsResults:)` reads, leaving out the large `wiredTiger` section.
    public static let pipeline: [BSONDocument] = [
        ["$collStats": ["storageStats": [:]]],
        [
            "$project": [
                "_id": 0, "shard": 1, "count": "$storageStats.count", "size": "$storageStats.size",
                "storageSize": "$storageStats.storageSize", "freeStorageSize": "$storageStats.freeStorageSize",
                "nindexes": "$storageStats.nindexes", "totalIndexSize": "$storageStats.totalIndexSize",
            ]
        ],
    ]

    /// Sums the documents `pipeline` returns: one per shard on a sharded cluster, one otherwise.
    public init(collStatsResults results: [BSONDocument]) {
        func total(_ key: String) -> Int64? {
            let values = results.compactMap { ExplainSummarizer.integer($0[key]) }
            return values.isEmpty ? nil : values.reduce(0, &+)
        }
        let indexCounts = results.compactMap { ExplainSummarizer.integer($0["nindexes"]) }
        self.init(
            count: total("count"), dataSize: total("size"), storageSize: total("storageSize"),
            freeStorageSize: total("freeStorageSize"),
            // Each shard has the same indexes, so the count is per shard, not a sum.
            indexCount: indexCounts.max(), indexSize: total("totalIndexSize"), shards: max(results.count, 1))
    }
}

/// A database's totals from `dbStats` (UI-08).
public struct DatabaseStats: Hashable, Sendable {
    public var collections: Int64?
    public var views: Int64?
    public var objects: Int64?
    public var dataSize: Int64?
    public var storageSize: Int64?
    public var indexes: Int64?
    public var indexSize: Int64?
    /// The volume holding the database; nil on sharded clusters, where the numbers mix several machines.
    public var filesystemUsed: Int64?
    public var filesystemTotal: Int64?

    public init(
        collections: Int64? = nil, views: Int64? = nil, objects: Int64? = nil, dataSize: Int64? = nil,
        storageSize: Int64? = nil, indexes: Int64? = nil, indexSize: Int64? = nil, filesystemUsed: Int64? = nil,
        filesystemTotal: Int64? = nil
    ) {
        self.collections = collections
        self.views = views
        self.objects = objects
        self.dataSize = dataSize
        self.storageSize = storageSize
        self.indexes = indexes
        self.indexSize = indexSize
        self.filesystemUsed = filesystemUsed
        self.filesystemTotal = filesystemTotal
    }

    /// Parses a `dbStats` reply (run with `scale: 1`).
    public init(dbStatsReply reply: BSONDocument) {
        func value(_ key: String) -> Int64? { ExplainSummarizer.integer(reply[key]) }
        let isSharded = reply["raw"] != nil
        self.init(
            collections: value("collections"), views: value("views"), objects: value("objects"),
            dataSize: value("dataSize"), storageSize: value("storageSize"), indexes: value("indexes"),
            indexSize: value("indexSize"), filesystemUsed: isSharded ? nil : value("fsUsedSize"),
            filesystemTotal: isSharded ? nil : value("fsTotalSize"))
    }
}

/// The user can't read a collection's or database's statistics (server error 13). The overview stops asking.
public struct StatsNotAllowed: Error, Sendable, Hashable {
    public var problem: Problem
    public init(_ problem: Problem) { self.problem = problem }
}

/// Byte counts for display: "0 B", "12.4 MB" (decimal units, as Finder and Compass use).
public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        // "0 bytes", not "Zero KB".
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }
}
