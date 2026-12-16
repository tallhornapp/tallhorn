import BSONCore
import Foundation

/// Turns a raw `explain` (`executionStats` verbosity) into an `ExplainSummary` (EXP-01).
///
/// Handles the output shapes of MongoDB 4.4–8.0:
/// - classic finds: `queryPlanner.winningPlan` is a stage tree (`stage`, `inputStage`, `inputStages`);
/// - the slot-based engine (6.0+): the tree is under `winningPlan.queryPlan`, next to `slotBasedPlan`, and
///   `executionStages` holds lower-case SBE stages;
/// - aggregations: either a `stages` array whose first element is `$cursor` (the query layer), or, when the
///   whole pipeline was pushed down, the same top-level `queryPlanner` a find has;
/// - sharded finds: `queryPlanner.winningPlan.shards[]` with per-shard plans and
///   `executionStats.executionStages.shards[]` with per-shard stats; sharded aggregations: a `shards`
///   document keyed by shard name, each value being that shard's own explain.
///
/// Anything unrecognised degrades to `.unknown` with whatever counts are present; it never fails.
public enum ExplainSummarizer {
    /// A collection scan reading at least this many documents, for a small share of them, is "poor".
    public static let largeScanThreshold: Int64 = 1_000
    /// Examined-per-returned ratios above this are "fair" …
    public static let fairRatio: Double = 10
    /// … and above this "poor".
    public static let poorRatio: Double = 100

    public static func summarize(_ explain: BSONDocument, locale: Locale = .current) -> ExplainSummary {
        finalized(parse(explain, locale: locale), locale: locale)
    }

    // MARK: - Shapes

    static func parse(_ explain: BSONDocument, locale: Locale) -> ExplainSummary {
        if let shards = explain["shards"]?.asDocument {
            let parts = shards.compactMap { element -> ExplainSummary.Shard? in
                guard let body = element.value.asDocument else { return nil }
                return ExplainSummary.Shard(
                    name: element.key, summary: finalized(parse(body, locale: locale), locale: locale))
            }
            return combine(parts, routerStage: nil, totals: nil)
        }
        if let stages = explain["stages"]?.asArray { return parseStages(stages) }
        let planner = explain["queryPlanner"]?.asDocument
        let stats = explain["executionStats"]?.asDocument
        if let router = planner?["winningPlan"]?.asDocument, let shardPlans = router["shards"]?.asArray {
            return parseShardedFind(router: router, shardPlans: shardPlans, stats: stats, locale: locale)
        }
        return parseUnit(planner: planner, stats: stats)
    }

    /// One query-layer explain: a `queryPlanner` and its `executionStats`.
    static func parseUnit(planner: BSONDocument?, stats: BSONDocument?) -> ExplainSummary {
        var summary = ExplainSummary()
        let winning = planner?["winningPlan"]?.asDocument
        let planRoot = winning.flatMap { $0["queryPlan"]?.asDocument ?? ($0["stage"] == nil ? nil : $0) }
        let executionRoot = stats?["executionStages"]?.asDocument
        summary.rejectedPlanCount = planner?["rejectedPlans"]?.asArray?.count ?? 0
        if let stats {
            summary.returned = integer(stats["nReturned"])
            summary.keysExamined = integer(stats["totalKeysExamined"])
            summary.docsExamined = integer(stats["totalDocsExamined"])
            summary.executionTimeMillis = integer(stats["executionTimeMillis"])
            if stats["executionSuccess"] == .bool(false) { summary.errorMessage = failure(stats) }
        }
        // Without a plan tree (unusual servers, or an explain trimmed to its stats), the execution tree still
        // tells how the data was read.
        let nodes = flatten(planRoot ?? executionRoot)
        let executionNodes = flatten(executionRoot)
        summary.stages = nodes.map(stageName)
        summary.access = access(of: nodes)
        summary.indexesUsed = unique(nodes.compactMap { $0["indexName"]?.asString })
        summary.hasBlockingSort = (nodes + executionNodes).contains { stageName($0) == "SORT" }
        summary.matched = groupInput(executionNodes) ?? summary.returned
        // The classic engine's execution tree mirrors the plan and carries each stage's numbers; the slot-based
        // engine's is a lower-level program, so its flow is the plan's stages without numbers.
        if let executionRoot, isClassic(executionRoot) {
            summary.planStages = planStages(executionRoot, withStats: true)
        } else if let planRoot {
            summary.planStages = withTotals(planStages(planRoot, withStats: false), from: summary)
        }
        return summary
    }

    /// A slot-based plan has no per-stage numbers, but the totals belong to known stages: what came out to the top,
    /// keys to the index scan, documents to the stage that read them. Only when one stage of a kind could own them.
    static func withTotals(_ stages: [ExplainSummary.PlanStage], from summary: ExplainSummary)
        -> [ExplainSummary.PlanStage]
    {
        guard !stages.isEmpty else { return stages }
        var stages = stages
        stages[0].returned = summary.returned
        let keyStages = stages.indices.filter { indexScanStages.contains(stages[$0].name) }
        if keyStages.count == 1 { stages[keyStages[0]].keysExamined = summary.keysExamined }
        let documentStages = stages.indices.filter {
            collectionScanStages.contains(stages[$0].name) || stages[$0].name == "FETCH"
        }
        if documentStages.count == 1 { stages[documentStages[0]].docsExamined = summary.docsExamined }
        return stages
    }

    /// An aggregation's `stages`: `$cursor` first (when the query layer ran), then the pipeline's own stages.
    static func parseStages(_ values: [BSONValue]) -> ExplainSummary {
        let stages = values.compactMap(\.asDocument)
        var summary = ExplainSummary()
        var rest = stages[...]
        if let cursor = stages.first?["$cursor"]?.asDocument {
            summary = parseUnit(
                planner: cursor["queryPlanner"]?.asDocument, stats: cursor["executionStats"]?.asDocument)
            rest = rest.dropFirst()
        }
        summary.pipelineStages = rest.compactMap { stage in stage.keys.first { $0.hasPrefix("$") } }
        summary.planStages = pipelinePlanStages(Array(rest), after: summary) + summary.planStages
        if summary.pipelineStages.contains("$sort") { summary.hasBlockingSort = true }
        for stage in rest {
            // `$lookup` (5.0+) reports the work done on the foreign collection.
            if let docs = integer(stage["totalDocsExamined"]) {
                summary.docsExamined = (summary.docsExamined ?? 0) + docs
            }
            if let keys = integer(stage["totalKeysExamined"]) {
                summary.keysExamined = (summary.keysExamined ?? 0) + keys
            }
        }
        if let last = stages.last {
            if let returned = integer(last["nReturned"]) { summary.returned = returned }
            if let millis = integer(last["executionTimeMillisEstimate"]) {
                summary.executionTimeMillis = max(summary.executionTimeMillis ?? 0, millis)
            }
        }
        if summary.matched == nil { summary.matched = summary.returned }
        if summary.stages.isEmpty { summary.access = .unknown(stage: summary.pipelineStages.first) }
        return summary
    }

    static func parseShardedFind(
        router: BSONDocument, shardPlans: [BSONValue], stats: BSONDocument?, locale: Locale
    ) -> ExplainSummary {
        let executions = stats?["executionStages"]?.asDocument?["shards"]?.asArray?.compactMap(\.asDocument) ?? []
        var parts: [ExplainSummary.Shard] = []
        for (index, value) in shardPlans.enumerated() {
            guard let plan = value.asDocument else { continue }
            let name =
                plan["shardName"]?.asString
                ?? String(localized: "explainSummarizer.shard", defaultValue: "Shard \(index + 1)")
            let execution =
                executions.first { $0["shardName"]?.asString == name }
                ?? (executions.indices.contains(index) ? executions[index] : nil)
            let summary = finalized(parseUnit(planner: plan, stats: execution), locale: locale)
            parts.append(ExplainSummary.Shard(name: name, summary: summary))
        }
        return combine(parts, routerStage: router["stage"]?.asString, totals: stats)
    }

    /// Aggregates per-shard summaries. The router's totals win when it reports them (sharded finds).
    static func combine(
        _ shards: [ExplainSummary.Shard], routerStage: String?, totals: BSONDocument?
    ) -> ExplainSummary {
        let parts = shards.map(\.summary)
        var summary = ExplainSummary()
        summary.shards = shards
        summary.stages = (routerStage.map { [$0] } ?? []) + (parts.first?.stages ?? [])
        summary.pipelineStages = parts.first?.pipelineStages ?? []
        summary.access = combinedAccess(parts.map(\.access))
        summary.indexesUsed = unique(parts.flatMap(\.indexesUsed))
        summary.rejectedPlanCount = parts.reduce(0) { $0 + $1.rejectedPlanCount }
        summary.hasBlockingSort = parts.contains(where: \.hasBlockingSort)
        summary.errorMessage = parts.lazy.compactMap(\.errorMessage).first
        summary.keysExamined = integer(totals?["totalKeysExamined"]) ?? sum(parts.map(\.keysExamined))
        summary.docsExamined = integer(totals?["totalDocsExamined"]) ?? sum(parts.map(\.docsExamined))
        summary.returned = integer(totals?["nReturned"]) ?? sum(parts.map(\.returned))
        summary.matched = sum(parts.map(\.matched))
        summary.executionTimeMillis =
            integer(totals?["executionTimeMillis"]) ?? parts.compactMap(\.executionTimeMillis).max()
        if let totals, totals["executionSuccess"] == .bool(false) { summary.errorMessage = failure(totals) }
        return summary
    }

    // MARK: - Plan trees

    private static let childKeys = ["inputStage", "inputStages", "outerStage", "innerStage", "thenStage", "elseStage"]

    /// Pre-order walk of a plan or execution tree.
    static func flatten(_ root: BSONDocument?) -> [BSONDocument] {
        guard let root else { return [] }
        var nodes = [root]
        for key in childKeys {
            switch root[key] {
            case .document(let child)?: nodes += flatten(child)
            case .array(let children)?: nodes += children.values.compactMap(\.asDocument).flatMap { flatten($0) }
            default: break
            }
        }
        return nodes
    }

    /// Upper-cased so SBE execution stages (`scan`, `ixseek`, `sort`) compare like classic ones.
    static func stageName(_ node: BSONDocument) -> String {
        node["stage"]?.asString?.uppercased() ?? "?"
    }

    private static let collectionScanStages: Set<String> = ["COLLSCAN", "SCAN"]
    private static let indexScanStages: Set<String> = [
        "IXSCAN", "DISTINCT_SCAN", "EXPRESS_IXSCAN", "IXSEEK", "IXSCAN_GENERIC",
    ]

    /// The primary access: any collection scan dominates (it's what costs), then point lookups, counts, index
    /// scans, and EOF.
    static func access(of nodes: [BSONDocument]) -> ExplainAccess {
        if nodes.contains(where: { collectionScanStages.contains(stageName($0)) }) { return .collectionScan }
        if nodes.contains(where: isIdLookup) { return .idHack }
        if let count = nodes.first(where: { stageName($0) == "COUNT_SCAN" }) {
            return .countScan(name: count["indexName"]?.asString ?? "", keyPattern: keyPattern(count))
        }
        let scan =
            nodes.first { indexScanStages.contains(stageName($0)) }
            ?? nodes.first { $0["indexName"]?.asString != nil }
        if let scan {
            return .indexScan(
                name: scan["indexName"]?.asString ?? "", keyPattern: keyPattern(scan),
                direction: scan["direction"]?.asString == "backward" ? .backward : .forward,
                isMultiKey: scan["isMultiKey"] == .bool(true))
        }
        if nodes.contains(where: { stageName($0) == "EOF" }) { return .eof }
        return .unknown(stage: nodes.first.map(stageName))
    }

    private static func isIdLookup(_ node: BSONDocument) -> Bool {
        switch stageName(node) {
        case "IDHACK", "EXPRESS_CLUSTERED_IXSCAN": true
        case "EXPRESS_IXSCAN": node["indexName"]?.asString == "_id_"
        default: false
        }
    }

    /// `keyPattern` is a document, except in 8.0's express stages where it's text like `{ _id: 1 }`.
    static func keyPattern(_ node: BSONDocument) -> BSONDocument {
        switch node["keyPattern"] {
        case .document(let pattern)?: return pattern
        case .string(let text)?: return (try? ShellParser().parseDocument(text)) ?? BSONDocument()
        default: return BSONDocument()
        }
    }

    /// Documents that reached a pushed-down `$group` (SBE `group` stage): the query layer's real output.
    static func groupInput(_ executionNodes: [BSONDocument]) -> Int64? {
        guard let group = executionNodes.first(where: { stageName($0) == "GROUP" }),
            let input = group["inputStage"]?.asDocument
        else { return nil }
        return integer(input["nReturned"])
    }

    static func combinedAccess(_ accesses: [ExplainAccess]) -> ExplainAccess {
        if accesses.contains(.collectionScan) { return .collectionScan }
        let informative = accesses.first {
            switch $0 {
            case .eof, .unknown: false
            default: true
            }
        }
        if let informative { return informative }
        if accesses.contains(.eof) { return .eof }
        return accesses.first ?? .unknown(stage: nil)
    }

    // MARK: - Plan flow

    /// Classic execution stages are upper case (`IXSCAN`); slot-based ones lower case (`ixseek`).
    static func isClassic(_ node: BSONDocument) -> Bool {
        guard let stage = node["stage"]?.asString else { return false }
        return stage == stage.uppercased()
    }

    /// A plan or execution tree as a flow, top stage first. A chain stays at one depth; the inputs of a stage with
    /// several go one level deeper.
    static func planStages(_ root: BSONDocument, withStats: Bool) -> [ExplainSummary.PlanStage] {
        var stages: [ExplainSummary.PlanStage] = []
        func visit(_ node: BSONDocument, depth: Int) {
            let children = childNodes(node)
            var stage = ExplainSummary.PlanStage(name: stageName(node), depth: depth, detail: detail(of: node))
            stage.isMultiKey = node["isMultiKey"] == .bool(true)
            if withStats {
                stage.returned = integer(node["nReturned"])
                stage.keysExamined = integer(node["keysExamined"])
                stage.docsExamined = integer(node["docsExamined"])
                if let time = integer(node["executionTimeMillisEstimate"]) {
                    let inputs = sum(children.map { integer($0["executionTimeMillisEstimate"]) }) ?? 0
                    stage.ownMillis = max(0, difference(time, inputs))
                }
                stage.sortedBytes = integer(node["totalDataSizeSorted"])
                stage.spilledToDisk =
                    node["usedDisk"] == .bool(true) || (integer(node["spills"]) ?? 0) > 0
            }
            stages.append(stage)
            for child in children { visit(child, depth: children.count > 1 ? depth + 1 : depth) }
        }
        visit(root, depth: 0)
        return stages
    }

    /// An aggregation's own stages, the last (whose output the client gets) first. Their time estimates add up
    /// along the pipeline, so each stage's own time is its estimate less the one before it.
    static func pipelinePlanStages(_ stages: [BSONDocument], after query: ExplainSummary) -> [ExplainSummary.PlanStage]
    {
        var result: [ExplainSummary.PlanStage] = []
        var previous = sum(query.planStages.map(\.ownMillis)) ?? 0
        for stage in stages {
            guard let name = stage.keys.first(where: { $0.hasPrefix("$") }) else { continue }
            var plan = ExplainSummary.PlanStage(name: name, detail: pipelineDetail(stage[name]))
            plan.returned = integer(stage["nReturned"])
            plan.docsExamined = integer(stage["totalDocsExamined"])
            plan.keysExamined = integer(stage["totalKeysExamined"])
            if let time = integer(stage["executionTimeMillisEstimate"]) {
                plan.ownMillis = max(0, difference(time, previous))
                previous = max(previous, time)
            }
            plan.spilledToDisk = stage["usedDisk"] == .bool(true) || (integer(stage["spills"]) ?? 0) > 0
            result.append(plan)
        }
        return result.reversed()
    }

    private static func childNodes(_ node: BSONDocument) -> [BSONDocument] {
        childKeys.flatMap { key -> [BSONDocument] in
            switch node[key] {
            case .document(let child)?: [child]
            case .array(let children)?: children.values.compactMap(\.asDocument)
            default: []
            }
        }
    }

    /// The one detail that says most about a stage.
    static func detail(of node: BSONDocument) -> String {
        // `foreignCollection` is a namespace (`shop.orders`): the collection is what people know.
        if let namespace = node["foreignCollection"]?.asString {
            let foreign = namespace.split(separator: ".", maxSplits: 1).last.map(String.init) ?? namespace
            return node["indexName"]?.asString.map { foreign + " · " + $0 } ?? foreign
        }
        // The name alone: the index's key fields are shown on their own line.
        if let index = node["indexName"]?.asString { return index }
        if let pattern = node["sortPattern"]?.asDocument { return compact(pattern) }
        if let amount = integer(node["limitAmount"] ?? node["skipAmount"]) { return String(amount) }
        if let filter = node["filter"]?.asDocument, !filter.isEmpty { return compact(filter) }
        if let projection = node["transformBy"]?.asDocument { return compact(projection) }
        return ""
    }

    /// A pipeline stage's spec, short: `{_id: "$status", n: {$sum: 1}}` or `"orders_by_status"`.
    private static func pipelineDetail(_ spec: BSONValue?) -> String {
        switch spec {
        // `$sort` explains as `{sortKey: {…}}`: the keys are what matter.
        case .document(let document)? where document.keys == ["sortKey"]:
            document["sortKey"]?.asDocument.map(compact) ?? compact(document)
        case .document(let document)?: compact(document)
        case let value?: ShellSyntax.render(value)
        case nil: ""
        }
    }

    // MARK: - Derived fields

    static func finalized(_ summary: ExplainSummary, locale: Locale) -> ExplainSummary {
        var summary = summary
        // A count scan walks keys without producing documents, so a ratio would only mislead.
        let isCount = if case .countScan = summary.access { true } else { false }
        if !isCount, summary.keysExamined != nil || summary.docsExamined != nil,
            let base = summary.matched ?? summary.returned
        {
            let examined = max(summary.keysExamined ?? 0, summary.docsExamined ?? 0)
            summary.examinedPerReturned = Double(examined) / Double(max(base, 1))
        }
        summary.verdict = verdict(for: summary, locale: locale)
        summary.planDescription = planDescription(for: summary)
        return summary
    }

    static func verdict(for summary: ExplainSummary, locale: Locale) -> ExplainSummary.Verdict {
        func number(_ value: Int64) -> String { value.formatted(.number.locale(locale)) }
        var findings: [(ExplainSummary.Rating, String)] = []
        if let message = summary.errorMessage {
            findings.append(
                (
                    .poor,
                    String(
                        localized: "explainSummarizer.theQueryFailedOn",
                        defaultValue: "The query failed on the server: \(message)")
                ))
        }
        let base = summary.matched ?? summary.returned
        let ratio = summary.examinedPerReturned
        if case .collectionScan = summary.access {
            if let docs = summary.docsExamined, let base, docs >= largeScanThreshold, let ratio, ratio > fairRatio {
                findings.append(
                    (
                        .poor,
                        String(
                            localized: "explainSummarizer.collscanOverDocumentsTo",
                            defaultValue: "COLLSCAN over \(number(docs)) documents to return \(number(base))")
                    ))
            } else {
                findings.append(
                    (
                        .fair,
                        String(
                            localized: "explainSummarizer.readsTheWholeCollection",
                            defaultValue: "Reads the whole collection: no index supports this filter")
                    ))
            }
        } else if let ratio, ratio > fairRatio {
            // (A server's absurd counters give a ratio no Int64 holds; converting it would trap.)
            let perResult = number(Int64(exactly: ratio.rounded()) ?? .max)
            findings.append(
                (
                    ratio > poorRatio ? .poor : .fair,
                    String(
                        localized: "explainSummarizer.examinesKeysOrDocuments",
                        defaultValue: "Examines \(perResult) keys or documents for each document returned")
                ))
        }
        if summary.hasBlockingSort {
            findings.append(
                (
                    .fair,
                    String(
                        localized: "explainSummarizer.sortsInMemoryNo",
                        defaultValue: "Sorts in memory: no index supports the sort order")
                ))
        }
        if findings.isEmpty, let praise = praise(summary.access) { findings.append((.good, praise)) }
        let rating = findings.map(\.0).max() ?? .good
        let ordered = findings.enumerated().sorted { ($0.element.0, $1.offset) > ($1.element.0, $0.offset) }
        return ExplainSummary.Verdict(rating: rating, reasons: ordered.map(\.element.1))
    }

    private static func praise(_ access: ExplainAccess) -> String? {
        switch access {
        case .indexScan(let name, _, _, _):
            String(localized: "explainSummarizer.usesTheIndex", defaultValue: "Uses the index \(name)")
        case .countScan(let name, _):
            String(localized: "explainSummarizer.countsFromTheIndex", defaultValue: "Counts from the index \(name)")
        case .idHack:
            String(localized: "explainSummarizer.looksUpASingle", defaultValue: "Looks up a single document by _id")
        case .eof:
            String(
                localized: "explainSummarizer.nothingCanMatchSo", defaultValue: "Nothing can match, so nothing is read")
        case .collectionScan, .unknown: nil
        }
    }

    static func planDescription(for summary: ExplainSummary) -> String {
        let distinct = unique(summary.shards.map(\.summary.planDescription))
        if distinct.count > 1 { return distinct.joined(separator: " | ") }
        var text: String
        switch summary.access {
        case .collectionScan: text = "COLLSCAN"
        case .indexScan(let name, let pattern, _, _): text = "IXSCAN " + (pattern.isEmpty ? name : compact(pattern))
        case .countScan(let name, let pattern): text = "COUNT_SCAN " + (pattern.isEmpty ? name : compact(pattern))
        case .idHack: text = "IDHACK"
        case .eof: text = "EOF"
        case .unknown(let stage): text = stage ?? "UNKNOWN"
        }
        if summary.hasBlockingSort { text += " + SORT" }
        return text
    }

    /// `{status: 1, createdAt: -1}`, `{_fts: "text", _ftsx: 1}`.
    package static func compact(_ pattern: BSONDocument) -> String {
        let fields = pattern.map { element -> String in
            let bare = element.key.allSatisfy { $0.isLetter || $0.isNumber || "_$.*".contains($0) }
            let key = bare && !element.key.isEmpty ? element.key : ShellSyntax.quoted(element.key)
            let value: String =
                switch element.value {
                case .int32(let n): String(n)
                case .int64(let n): String(n)
                // Whole numbers read as integers; anything Int64 can't hold (1e19) stays a double rather than trapping.
                case .double(let n): Int64(exactly: n).map { String($0) } ?? ShellSyntax.render(element.value)
                case .string(let s): ShellSyntax.quoted(s)
                default: ShellSyntax.render(element.value)
                }
            return "\(key): \(value)"
        }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    // MARK: - Values

    package static func integer(_ value: BSONValue?) -> Int64? {
        switch value {
        case .int32(let n)?: Int64(n)
        case .int64(let n)?: n
        case .double(let n)? where n.isFinite && abs(n) < 9.2e18: Int64(n)
        default: nil
        }
    }

    private static func failure(_ stats: BSONDocument) -> String {
        stats["errorMessage"]?.asString
            ?? String(localized: "explainSummarizer.theServerStoppedThe", defaultValue: "The server stopped the query.")
    }

    /// `a - b` for counters the server sent, saturating like `sum`.
    static func difference(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.subtractingReportingOverflow(b)
        return overflow ? (b > 0 ? .min : .max) : result
    }

    /// Per-shard counters come from the server: absurd values saturate instead of overflowing (which would trap).
    static func sum(_ values: [Int64?]) -> Int64? {
        let present = values.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        return present.reduce(0) { total, value in
            let (result, overflow) = total.addingReportingOverflow(value)
            return overflow ? (value < 0 ? .min : .max) : result
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}

extension BSONValue {
    package var asDocument: BSONDocument? {
        if case .document(let document) = self { return document }
        return nil
    }

    fileprivate var asArray: [BSONValue]? {
        if case .array(let array) = self { return array.values }
        return nil
    }

    package var asString: String? {
        if case .string(let string) = self { return string }
        return nil
    }
}
