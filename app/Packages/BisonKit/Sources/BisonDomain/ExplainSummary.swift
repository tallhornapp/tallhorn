import BSONCore
import Foundation

/// Which way an index was walked.
public enum IndexScanDirection: String, Hashable, Sendable {
    case forward, backward
}

/// How a query reads its data: the "primary access" of a plan (EXP-01).
public enum ExplainAccess: Hashable, Sendable {
    /// Every document of the collection is read (`COLLSCAN`).
    case collectionScan
    /// An index is walked (`IXSCAN`, `DISTINCT_SCAN`, `EXPRESS_IXSCAN`, text and geo scans).
    case indexScan(name: String, keyPattern: BSONDocument, direction: IndexScanDirection, isMultiKey: Bool)
    /// A point lookup by `_id` (`IDHACK`, or `EXPRESS_IXSCAN` on `_id_` in 8.0+).
    case idHack
    /// The count comes straight from an index (`COUNT_SCAN`).
    case countScan(name: String, keyPattern: BSONDocument)
    /// Nothing can match, so nothing is read (`EOF`, e.g. a missing collection or contradictory bounds).
    case eof
    /// A plan Bison doesn't recognise; `stage` is its top stage when there is one.
    case unknown(stage: String?)

    /// The index the access uses, if any.
    public var indexName: String? {
        switch self {
        case .indexScan(let name, _, _, _), .countScan(let name, _): name
        case .idHack: "_id_"
        case .collectionScan, .eof, .unknown: nil
        }
    }
}

/// The summary card of an explain (EXP-01): winning plan, index, work done, and a verdict.
///
/// Counts are nil when the server didn't report them (for example an explain without `executionStats`).
public struct ExplainSummary: Hashable, Sendable {
    public enum Rating: Int, Hashable, Sendable, Comparable, CaseIterable {
        case good, fair, poor

        public static func < (lhs: Rating, rhs: Rating) -> Bool { lhs.rawValue < rhs.rawValue }

        public var title: String {
            switch self {
            case .good: String(localized: "explainSummary.good", defaultValue: "Good")
            case .fair: String(localized: "explainSummary.fair", defaultValue: "Fair")
            case .poor: String(localized: "explainSummary.poor", defaultValue: "Poor")
            }
        }
    }

    /// A rating with the human-readable reasons behind it (the worst finding first).
    public struct Verdict: Hashable, Sendable {
        public var rating: Rating
        public var reasons: [String]

        public init(rating: Rating, reasons: [String]) {
            self.rating = rating
            self.reasons = reasons
        }
    }

    /// One shard's own summary, for sharded deployments.
    public struct Shard: Hashable, Sendable {
        public var name: String
        public var summary: ExplainSummary

        public init(name: String, summary: ExplainSummary) {
            self.name = name
            self.summary = summary
        }
    }

    /// The winning plan's stages from the top down, e.g. `["LIMIT", "FETCH", "IXSCAN"]`. Branching stages
    /// (`OR`, `SORT_MERGE`, lookups) list each branch in turn. Sharded plans start with the router stage
    /// (`SHARD_MERGE`, `SINGLE_SHARD`) followed by the first shard's plan.
    public var stages: [String] = []
    /// Aggregation stages that run after the query layer, e.g. `["$group", "$sort"]`; empty for finds.
    public var pipelineStages: [String] = []
    public var access: ExplainAccess = .unknown(stage: nil)
    /// Every index the winning plan reads, in plan order, without duplicates.
    public var indexesUsed: [String] = []
    public var keysExamined: Int64?
    public var docsExamined: Int64?
    /// Documents the operation returned to the client.
    public var returned: Int64?
    /// Documents the query layer produced before grouping (`$group`, `$count`, …); equals `returned` for finds.
    /// The base of the examined:returned ratio, so a `$group` that folds 10,000 matches into 3 isn't "poor".
    public var matched: Int64?
    public var executionTimeMillis: Int64?
    public var rejectedPlanCount = 0
    /// A blocking, in-memory sort: a `SORT` stage in the plan or a `$sort` the pipeline runs itself.
    public var hasBlockingSort = false
    /// The server's message when execution failed (e.g. the sort ran out of memory or `maxTimeMS` expired).
    public var errorMessage: String?
    /// Per-shard summaries; empty for unsharded deployments.
    public var shards: [Shard] = []
    /// The winning plan as a flow, top stage first (what the client receives comes out of it), for the plan view.
    /// Empty for sharded deployments, whose plans are per shard.
    public var planStages: [PlanStage] = []
    /// Keys or documents examined (whichever is larger) per matched document; nil without execution
    /// stats and for count scans (which examine keys but produce no documents).
    public var examinedPerReturned: Double?
    public var verdict = Verdict(rating: .good, reasons: [])
    /// One compact line for badges and MCP output, e.g. `IXSCAN {status: 1, createdAt: -1}` or `COLLSCAN + SORT`.
    public var planDescription = ""

    /// One stage of the winning plan, with what it did (EXP-01's plan view, the start of EXP-02).
    public struct PlanStage: Hashable, Sendable {
        /// `IXSCAN`, `FETCH`, `SORT`; an aggregation's own stages keep their `$` name (`$group`).
        public var name: String
        /// 0 at the top. A chain stays at one level; the inputs of a stage with several (`OR`, a hash join) sit one
        /// level deeper.
        public var depth: Int
        /// What the stage works with, e.g. `status_1_createdAt_-1 {status: 1, createdAt: -1}`, `{total: -1}`, `20`.
        public var detail: String
        /// Documents (or keys) the stage passed on.
        public var returned: Int64?
        public var keysExamined: Int64?
        public var docsExamined: Int64?
        /// Time spent in this stage itself: the server's estimate includes its inputs', so theirs is taken off.
        public var ownMillis: Int64?
        /// Bytes an in-memory sort held.
        public var sortedBytes: Int64?
        /// The sort (or group) ran out of memory and wrote to disk.
        public var spilledToDisk: Bool
        public var isMultiKey: Bool

        public init(
            name: String, depth: Int = 0, detail: String = "", returned: Int64? = nil, keysExamined: Int64? = nil,
            docsExamined: Int64? = nil, ownMillis: Int64? = nil, sortedBytes: Int64? = nil,
            spilledToDisk: Bool = false, isMultiKey: Bool = false
        ) {
            self.name = name
            self.depth = depth
            self.detail = detail
            self.returned = returned
            self.keysExamined = keysExamined
            self.docsExamined = docsExamined
            self.ownMillis = ownMillis
            self.sortedBytes = sortedBytes
            self.spilledToDisk = spilledToDisk
            self.isMultiKey = isMultiKey
        }
    }

    public init() {}

    /// True when the explain carried `executionStats` (counts and time), not just the plan.
    public var hasExecutionStats: Bool {
        returned != nil || keysExamined != nil || docsExamined != nil || executionTimeMillis != nil
    }
}
