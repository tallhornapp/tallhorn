import BSONCore
import Foundation

/// What a builder query returned (QRY-09).
public enum QueryResult: Hashable, Sendable {
    /// `find` or `aggregate` results; `hasMore` when there are more than were read.
    case documents([BSONDocument], hasMore: Bool)
    case count(Int64)
    /// `distinct` values, sorted.
    case values([BSONValue], hasMore: Bool)

    /// A count result (shown as "count: N").
    public var isCount: Bool {
        if case .count = self { return true }
        return false
    }

    public var itemCount: Int {
        switch self {
        case .documents(let documents, _): documents.count
        case .count: 1
        case .values(let values, _): values.count
        }
    }
}

/// Runs read-only `QueryStatement`s against a collection, a page at a time. Shared by the Query Builder and the
/// agent tools, so both read the same way: every call carries `maxTimeMS`, results are capped, and pipelines that
/// write are refused.
public struct QueryRunner: Sendable {
    public var pageSize: Int
    public var maxTimeMS: Int32

    public init(pageSize: Int = 50, maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS) {
        self.pageSize = max(pageSize, 1)
        self.maxTimeMS = maxTimeMS
    }

    public struct Refusal: Error, Hashable, Sendable {
        public let message: String
    }

    /// Runs `statement` on `namespace`, reading from `offset` (for "Show more").
    public func run(
        _ statement: QueryStatement, in namespace: MongoNamespace, client: any DatabaseClient, offset: Int = 0
    )
        async throws -> QueryResult
    {
        guard !statement.writesData else {
            throw Refusal(
                message: String(
                    localized: "queryRunner.pipelineWritesRefused",
                    defaultValue:
                        "This pipeline writes ($out or $merge), which can't run here. Run it from the collection's Aggregation section."
                )
            )
        }
        switch statement {
        case .find(_, let parts):
            let remaining = parts.limit.map { max($0 - offset, 0) }
            let batch = min(remaining ?? pageSize, pageSize)
            guard batch > 0 else { return .documents([], hasMore: false) }
            let page = try await client.find(
                FindQuery(
                    filter: parts.filter, projection: parts.projection, sort: parts.sort, collation: parts.collation,
                    skip: parts.skip + offset, limit: batch, maxTimeMS: maxTimeMS),
                in: namespace)
            let hasMore = page.hasMore && (remaining.map { $0 > batch } ?? true)
            return .documents(page.documents, hasMore: hasMore)
        case .aggregate(_, let pipeline):
            var paged = pipeline
            if offset > 0 { paged.append(["$skip": .int64(Int64(offset))]) }
            paged.append(["$limit": .int64(Int64(pageSize + 1))])
            let results = try await client.aggregate(
                paged, in: namespace, options: AggregateOptions(maxTimeMS: maxTimeMS, limit: pageSize + 1))
            return .documents(Array(results.prefix(pageSize)), hasMore: results.count > pageSize)
        case .count(_, let filter):
            return .count(try await client.count(filter, in: namespace, maxTimeMS: maxTimeMS))
        case .distinct(_, let field, let filter):
            let results = try await client.aggregate(
                Self.distinctPipeline(field: field, filter: filter, limit: pageSize + 1, skip: offset), in: namespace,
                options: AggregateOptions(maxTimeMS: maxTimeMS, limit: pageSize + 1))
            let values = results.prefix(pageSize).map { $0["value"] ?? .null }
            return .values(values, hasMore: results.count > pageSize)
        }
    }

    /// `distinct` as a pipeline: sorted, capped, and array values unwound as the `distinct` command does.
    public static func distinctPipeline(field: String, filter: BSONDocument, limit: Int, skip: Int = 0)
        -> [BSONDocument]
    {
        var pipeline: [BSONDocument] = [
            ["$match": .document(filter)],
            ["$project": ["_id": 0, "value": .string("$" + field)]],
            ["$unwind": "$value"],
            ["$group": ["_id": "$value"]],
            ["$sort": ["_id": 1]],
        ]
        if skip > 0 { pipeline.append(["$skip": .int64(Int64(skip))]) }
        pipeline.append(["$limit": .int64(Int64(limit))])
        pipeline.append(["$project": ["_id": 0, "value": "$_id"]])
        return pipeline
    }
}
