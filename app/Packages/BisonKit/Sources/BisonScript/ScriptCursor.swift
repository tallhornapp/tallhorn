import BSONCore
import BisonDomain
import Foundation

/// A cursor as a script describes it: `db.orders.find({…}).sort({…}).limit(5)` or `db.orders.aggregate([…])`.
struct ScriptCursorSpec: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case find, aggregate
    }

    var namespace: MongoNamespace
    var kind: Kind
    var filter: BSONDocument = [:]
    var projection: BSONDocument?
    var sort: BSONDocument?
    var collation: BSONDocument?
    var skip = 0
    var limit: Int?
    var maxTimeMS: Int32?
    var pipeline: [BSONDocument] = []
    var allowDiskUse = false

    /// The spec keys each kind of cursor honours; anything else is refused rather than silently ignored. `batchSize`
    /// and `comment` change neither what is read nor how, so they're accepted and left out.
    static func knownKeys(_ kind: Kind) -> Set<String> {
        switch kind {
        case .find:
            ["filter", "projection", "sort", "collation", "skip", "limit", "maxTimeMS", "batchSize", "comment"]
        case .aggregate:
            ["pipeline", "collation", "skip", "limit", "maxTimeMS", "allowDiskUse", "batchSize", "comment"]
        }
    }

    /// The pipeline stage that does what a find option does, for a script that gives an aggregation one.
    static let stageForFindOption: [String: String] = ["filter": "$match", "projection": "$project", "sort": "$sort"]

    init(namespace: MongoNamespace, kind: Kind) {
        self.namespace = namespace
        self.kind = kind
    }

    /// Reads `{ namespace: { database, collection }, kind, spec: { … } }` as the prelude sends it.
    init?(_ document: BSONDocument) {
        guard let namespace = document["namespace"]?.asDocument, let database = namespace["database"]?.asString,
            let collection = namespace["collection"]?.asString,
            let kind = document["kind"]?.asString.flatMap(Kind.init(rawValue:))
        else { return nil }
        self.namespace = MongoNamespace(database: database, collection: collection)
        self.kind = kind
        let spec = document["spec"]?.asDocument ?? [:]
        filter = spec["filter"]?.asDocument ?? [:]
        projection = spec["projection"]?.asDocument
        sort = spec["sort"]?.asDocument
        collation = spec["collation"]?.asDocument
        skip = max(0, spec["skip"].flatMap(ExplainSummarizer.integer).map { Int(clamping: $0) } ?? 0)
        // mongosh treats limit(0) as "no limit" and a negative limit as a single batch of that size. `magnitude`
        // keeps Int64.min from overflowing.
        limit = spec["limit"].flatMap(ExplainSummarizer.integer).map { Int(clamping: $0.magnitude) }
            .flatMap { $0 == 0 ? nil : $0 }
        maxTimeMS = spec["maxTimeMS"].flatMap(ExplainSummarizer.integer).map { Int32(clamping: $0) }
        allowDiskUse = spec["allowDiskUse"] == .bool(true)
        if case .array(let stages)? = spec["pipeline"] {
            pipeline = stages.compactMap { $0.value.asDocument }
        }
    }

    /// Whether the pipeline writes (`$out`/`$merge`), which runs once, after confirmation, and returns no documents.
    var writesData: Bool {
        kind == .aggregate && !SafetyValidator.writeStages(in: pipeline, database: namespace.database).isEmpty
    }

    /// The pipeline with the cursor's `skip()` and `limit()` as stages, as every read and explain of it runs.
    var pagedPipeline: [BSONDocument] {
        var stages = pipeline
        if skip > 0 { stages.append(["$skip": .int64(Int64(skip))]) }
        if let limit { stages.append(["$limit": .int64(Int64(limit))]) }
        return stages
    }

    /// Whether the cursor sets something a Results query can't carry (an aggregation's collation, `allowDiskUse`, its
    /// own time limit), so its results must be read here rather than handed to Results.
    var needsScriptRead: Bool {
        maxTimeMS != nil || allowDiskUse || (kind == .aggregate && collation != nil)
    }

    /// The same query as a Query Builder statement, so the Results tab can run and page it.
    var statement: QueryStatement {
        switch kind {
        case .find:
            .find(
                collection: namespace.collection,
                FindParts(
                    filter: filter, projection: projection, sort: sort, collation: collation, skip: skip, limit: limit))
        case .aggregate:
            .aggregate(collection: namespace.collection, pipeline: pagedPipeline)
        }
    }

    /// What the console shows when the cursor opens: `shop.orders.find({ status: "paid" }).sort({ _id: -1 })`.
    var shellText: String {
        func render(_ document: BSONDocument) -> String { ShellSyntax.render(.document(document)) }
        switch kind {
        case .find:
            var text = "\(namespace).find(\(render(filter))"
            if let projection { text += ", \(render(projection))" }
            text += ")"
            if let sort { text += ".sort(\(render(sort)))" }
            if skip > 0 { text += ".skip(\(skip))" }
            if let limit { text += ".limit(\(limit))" }
            return text
        case .aggregate:
            return
                "\(namespace).aggregate(\(ShellSyntax.render(.array(BSONDocument(array: pipeline.map { .document($0) })))))"
        }
    }
}

/// An open script cursor: its server cursor in the run's `CursorSession`, and how much it has read.
final class ScriptCursor {
    let spec: ScriptCursorSpec
    /// The cursor's id in the session once opened.
    var sessionID: Int?
    var fetched = 0
    var isExhausted = false

    init(spec: ScriptCursorSpec) {
        self.spec = spec
    }

    /// The read as a `CursorSession` request. Aggregations get their skip and limit as stages.
    var request: CursorRequest {
        switch spec.kind {
        case .find:
            return .find(
                FindQuery(
                    filter: spec.filter, projection: spec.projection, sort: spec.sort, collation: spec.collation,
                    skip: spec.skip, limit: spec.limit ?? 0))
        case .aggregate:
            return .aggregate(spec.pagedPipeline, allowDiskUse: spec.allowDiskUse, collation: spec.collation)
        }
    }
}
