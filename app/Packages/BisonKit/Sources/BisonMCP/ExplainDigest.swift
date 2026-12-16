import BSONCore
import BisonDomain
import Foundation
import MCPWire

/// A value-free summary of `explain` output: the winning plan's stages and indexes plus execution
/// statistics. Filters, index bounds and parsed queries are left out, so no data values reach the
/// agent (SPEC §6.4 `explain` at Show in app).
struct ExplainDigest: Sendable, Hashable {
    /// Leaf first, e.g. `["IXSCAN", "FETCH", "LIMIT"]`.
    var stages: [String] = []
    /// `IXSCAN {status: 1} → FETCH`.
    var plan: String = ""
    var indexes: [String] = []
    var rejectedPlans = 0
    var returned: Int64?
    var executionTimeMS: Int64?
    var keysExamined: Int64?
    var docsExamined: Int64?
    /// Aggregation stages that ran after the query layer (`$group`, `$project`, …).
    var pipelineStages: [String] = []

    init(explain: BSONDocument) {
        var planner: BSONDocument?
        var stats: BSONDocument?
        if case .document(let value)? = explain["queryPlanner"] { planner = value }
        if case .document(let value)? = explain["executionStats"] { stats = value }
        if case .array(let pipeline)? = explain["stages"] {
            for case .document(let stage) in pipeline.values {
                guard let name = stage.keys.first else { continue }
                if name == "$cursor", case .document(let cursor)? = stage[name] {
                    if case .document(let value)? = cursor["queryPlanner"] { planner = value }
                    if case .document(let value)? = cursor["executionStats"] { stats = value }
                } else {
                    pipelineStages.append(name)
                }
            }
        }
        if let planner {
            var winning: BSONDocument?
            if case .document(let value)? = planner["winningPlan"] {
                winning = value
                if case .document(let queryPlan)? = value["queryPlan"] { winning = queryPlan }
            }
            if let winning { walk(winning) }
            if case .array(let rejected)? = planner["rejectedPlans"] { rejectedPlans = rejected.count }
        }
        if let stats {
            returned = stats["nReturned"].flatMap(Self.integer)
            executionTimeMS = stats["executionTimeMillis"].flatMap(Self.integer)
            keysExamined = stats["totalKeysExamined"].flatMap(Self.integer)
            docsExamined = stats["totalDocsExamined"].flatMap(Self.integer)
        }
        let described = stageDescriptions + pipelineStages
        plan = described.isEmpty ? "unknown" : described.joined(separator: " → ")
    }

    private var stageDescriptions: [String] = []

    /// Depth-first, children before parents, so the list reads in execution order.
    private mutating func walk(_ node: BSONDocument) {
        if case .document(let input)? = node["inputStage"] { walk(input) }
        if case .array(let inputs)? = node["inputStages"] {
            for case .document(let input) in inputs.values { walk(input) }
        }
        guard case .string(let stage)? = node["stage"] else { return }
        stages.append(stage)
        var description = stage
        if case .document(let keys)? = node["keyPattern"] {
            description += " " + ShellSyntax.render(.document(keys), style: .compact)
        }
        if case .string(let index)? = node["indexName"] { indexes.append(index) }
        stageDescriptions.append(description)
    }

    static func integer(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let v): Int64(v)
        case .int64(let v): v
        case .double(let v) where v.isFinite: Int64(exactly: v.rounded())
        default: nil
        }
    }

    /// The summary as agents at `level` may see it: counts bucketed below Read (MCP-35).
    func json(level: AgentLevel) -> JSONValue {
        func count(_ value: Int64?) -> JSONValue {
            value.map { ResultShaper.count($0, level: level) } ?? .null
        }
        return [
            "plan": .string(plan),
            "stages": .array(stages.map(JSONValue.string)),
            "indexes": .array(indexes.map(JSONValue.string)),
            "pipeline_stages": .array(pipelineStages.map(JSONValue.string)),
            "rejected_plans": .int(Int64(rejectedPlans)),
            "stats": [
                "returned": count(returned),
                "keys_examined": count(keysExamined),
                "docs_examined": count(docsExamined),
                "execution_time_ms": executionTimeMS.map(JSONValue.int) ?? .null,
            ],
            "counts_bucketed": .bool(level < .read),
        ]
    }
}
