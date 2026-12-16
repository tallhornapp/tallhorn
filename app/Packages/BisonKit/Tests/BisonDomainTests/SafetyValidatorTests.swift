import BSONCore
import BisonDomain
import SuiteTestSupport
import Testing

private func d(_ document: BSONDocument) -> BSONValue { .document(document) }
private func a(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }
private let ns = MongoNamespace(database: "shop", collection: "orders")
private let agent = OperationActor.agent(clientName: "Claude Code")

// MARK: - Forbidden operators (MCP-30)

@Test("forbidden operators are found at any depth in pipelines", .spec("MCP-30"))
func forbiddenOperatorsDeepInPipeline() {
    let pipeline: [BSONDocument] = [
        ["$match": d(["status": "A"])],
        [
            "$facet": d([
                "byUser": a(
                    d([
                        "$lookup": d([
                            "from": "users",
                            "pipeline": a(
                                d([
                                    "$match": d([
                                        "$expr": d(["$function": d(["body": "f", "args": a(), "lang": "js"])])
                                    ])
                                ]),
                                d(["$unionWith": d(["coll": "x", "pipeline": a(d(["$match": d(["$where": "true"])]))])])
                            ),
                        ])
                    ])
                )
            ])
        ],
        ["$group": d(["_id": .null, "acc": d(["$accumulator": d(["init": "f"])])])],
    ]
    let findings = SafetyValidator.validate(.aggregate(ns, pipeline: pipeline), actor: agent)
        .filter { $0.code == .forbiddenOperator }
    #expect(
        findings.map(\.path) == [
            "pipeline[1].$facet.byUser[0].$lookup.pipeline[0].$match.$expr.$function",
            "pipeline[1].$facet.byUser[0].$lookup.pipeline[1].$unionWith.pipeline[0].$match.$where",
            "pipeline[2].$group.acc.$accumulator",
        ])
    #expect(findings.allSatisfy { $0.severity == .block })
    #expect(findings[1].message.contains("$where"))
}

@Test("forbidden operators are found in filters, projections, sorts, updates and index options", .spec("MCP-30"))
func forbiddenOperatorsEverywhere() {
    let whereFilter: BSONDocument = ["$and": a(d(["a": 1]), d(["$or": a(d(["$where": "this.a > 1"]))]))]
    let cases: [(DatabaseOperation, [String])] = [
        (.find(ns, filter: whereFilter), ["filter.$and[1].$or[0].$where"]),
        (
            .find(ns, filter: [:], projection: ["x": d(["$function": 1])], sort: ["$where": 1]),
            ["projection.x.$function", "sort.$where"]
        ),
        (.count(ns, filter: whereFilter), ["filter.$and[1].$or[0].$where"]),
        (.distinct(ns, field: "a", filter: ["$where": "1"]), ["filter.$where"]),
        (.delete(ns, filter: ["$where": "1"], multi: true), ["filter.$where"]),
        (.replace(ns, filter: ["$where": "1"], replacement: ["$where": "data"]), ["filter.$where"]),
        (
            .update(ns, filter: ["a": 1], update: .document(["$set": d(["b": d(["$function": 1])])]), multi: false),
            ["update.$set.b.$function"]
        ),
        (
            .update(
                ns, filter: ["a": 1],
                update: .pipeline([["$set": d(["b": d(["$accumulator": 1])])]]), multi: true),
            ["update[0].$set.b.$accumulator"]
        ),
        (
            .createIndex(ns, keys: ["a": 1], options: ["partialFilterExpression": d(["$where": "1"])]),
            ["options.partialFilterExpression.$where"]
        ),
        (.createIndex(ns, keys: ["$where": 1]), []),
        (.insert(ns, documents: [["$where": "data is not scanned"]]), []),
        (.find(ns, filter: ["where": "$where", "fn": d(["function": 1])]), []),
    ]
    for (operation, expected) in cases {
        let paths = SafetyValidator.forbiddenOperatorPaths(in: operation).map(\.path)
        #expect(paths == expected, "\(operation)")
    }
}

@Test("users may run server-side JavaScript on their own database; agents may not", .spec("MCP-30"))
func forbiddenOperatorsAreAgentOnly() {
    let operation = DatabaseOperation.find(ns, filter: ["$where": "this.a == 1"])
    #expect(SafetyValidator.validate(operation, actor: .user).isEmpty)
    #expect(SafetyValidator.validate(operation, actor: agent).map(\.code) == [.forbiddenOperator])
}

@Test("forbidden operator scan on a bare value, e.g. a pipeline argument before it's parsed", .spec("MCP-30"))
func forbiddenOperatorsInBareValue() {
    #expect(SafetyValidator.forbiddenOperatorPaths(in: a(d(["$where": 1]))).map(\.path) == ["[0].$where"])
    #expect(
        SafetyValidator.forbiddenOperatorPaths(in: d(["x": d(["$function": 1])]), path: "q").map(\.key) == ["$function"]
    )
    #expect(SafetyValidator.forbiddenOperatorPaths(in: .string("$where")).isEmpty)
}

// MARK: - Write stages (MCP-31, AGG-03)

@Test("write stages report their target namespace in every form", .spec("MCP-31", "AGG-03"))
func writeStageTargets() {
    let pipeline: [BSONDocument] = [
        ["$out": "a"],
        ["$out": d(["db": "other", "coll": "b"])],
        ["$out": d(["coll": "c"])],
        ["$merge": "d"],
        ["$merge": d(["into": "e", "on": "_id"])],
        ["$merge": d(["into": d(["db": "archive", "coll": "f"])])],
        ["$merge": d(["on": "_id"])],
        ["$out": 5],
        ["$facet": d(["x": a(d(["$out": "g"])), "notPipeline": 1])],
        ["$lookup": d(["from": "users", "pipeline": a(d(["$merge": "h"]))])],
        ["$unionWith": d(["coll": "logs", "pipeline": a(d(["$out": d(["db": 1, "coll": "i"])]))])],
    ]
    let stages = SafetyValidator.writeStages(in: pipeline, database: "shop")
    #expect(
        stages.map { $0.namespace?.description } == [
            "shop.a", "other.b", "shop.c", "shop.d", "shop.e", "archive.f", nil, nil, "shop.g", "shop.h", "shop.i",
        ])
    #expect(stages.map(\.stage).filter { $0 == "$merge" }.count == 5)
    #expect(stages[8].path == "pipeline[8].$facet.x[0].$out")
    #expect(stages[9].path == "pipeline[9].$lookup.pipeline[0].$merge")
}

@Test("write stages are blocked without the dedicated flag, for users and agents", .spec("MCP-31", "AGG-03"))
func writeStagesNeedTheFlag() {
    let pipeline: [BSONDocument] = [["$match": d(["a": 1])], ["$facet": d(["x": a(d(["$out": "t"]))])]]
    for actor in [OperationActor.user, agent] {
        let preview = SafetyValidator.validate(.aggregate(ns, pipeline: pipeline), actor: actor)
        #expect(preview.map(\.severity) == [.block])
        #expect(preview.first?.namespace == MongoNamespace(database: "shop", collection: "t"))
        #expect(preview.first?.message.contains("shop.t") == true)
        let run = SafetyValidator.validate(.aggregate(ns, pipeline: pipeline, writeStagesAllowed: true), actor: actor)
        #expect(run.map(\.severity) == [.warn])
        #expect(run.first?.code == .writeStage)
    }
    // $out isn't an append: the confirmation says the target's contents are replaced. $merge keeps its wording.
    let out = SafetyValidator.validate(
        .aggregate(ns, pipeline: [["$out": "users"]], writeStagesAllowed: true), actor: .user)
    #expect(
        out.first?.message == "$out → shop.users replaces everything in that collection with the pipeline’s results.")
    let merge = SafetyValidator.validate(
        .aggregate(ns, pipeline: [["$merge": "users"]], writeStagesAllowed: true), actor: .user)
    #expect(merge.first?.message == "$merge → shop.users writes to a collection.")
    let unknown = SafetyValidator.validate(.aggregate(ns, pipeline: [["$out": 1]]), actor: .user)
    #expect(unknown.first?.namespace == nil)
}

// MARK: - Referenced namespaces (MCP-02)

@Test("referenced namespaces cover lookups, graph lookups, unions and writes, recursively", .spec("MCP-02"))
func referencedNamespaces() {
    let pipeline: [BSONDocument] = [
        ["$lookup": d(["from": "users", "localField": "u", "foreignField": "_id", "as": "user"])],
        ["$lookup": d(["from": d(["db": "config", "coll": "chunks"]), "as": "c"])],
        ["$lookup": d(["pipeline": a(d(["$documents": a(d(["x": 1]))])), "as": "docs"])],
        ["$lookup": "malformed"],
        ["$graphLookup": d(["from": "tree", "startWith": "$p", "as": "t"])],
        ["$unionWith": "archive"],
        ["$unionWith": d(["coll": "logs", "pipeline": a(d(["$lookup": d(["from": "deep", "as": "z"])]))])],
        ["$unionWith": d(["pipeline": a(d(["$documents": a()]))])],
        ["$unionWith": 7],
        ["$facet": d(["f": a(d(["$graphLookup": d(["from": "inFacet", "as": "g"])]), "notAStage")])],
        ["$facet": "malformed"],
        ["$merge": d(["into": d(["db": "warehouse", "coll": "facts"])])],
    ]
    let refs = SafetyValidator.referencedNamespaces(pipeline, database: "shop")
    #expect(
        refs.map { $0.namespace?.description } == [
            "shop.users", "config.chunks", "shop.tree", "shop.archive", "shop.logs", "shop.deep", nil,
            "shop.inFacet", "warehouse.facts",
        ])
    #expect(refs.map(\.access) == Array(repeating: .read, count: 8) + [.write])
    #expect(refs[5].path == "pipeline[6].$unionWith.pipeline[0].$lookup")
    #expect(refs[7].path == "pipeline[9].$facet.f[0].$graphLookup")
}

// MARK: - Empty filters (MCP-25)

@Test(
    "logically empty filters are recognised",
    .spec("MCP-25"),
    arguments: [
        [:],
        ["$and": a()],
        ["$and": a(d([:]), d(["$and": a()]))],
        ["$or": a(d(["a": 1]), d([:]))],
        ["$or": a()],
        ["$nor": a()],
        ["$expr": true],
        ["$expr": 1],
        ["$expr": .int64(1)],
        ["$expr": 1.0],
        ["_id": d(["$exists": true])],
        ["$comment": "why", "$and": a(d(["$expr": true]))],
    ] as [BSONDocument]
)
func emptyFilters(filter: BSONDocument) {
    #expect(SafetyValidator.matchesEverything(filter))
}

@Test(
    "real filters are not empty",
    .spec("MCP-25"),
    arguments: [
        ["a": 1],
        ["$and": a(d([:]), d(["a": 1]))],
        ["$and": a(1)],
        ["$and": "x"],
        ["$or": a(d(["a": 1]))],
        ["$nor": a(d([:]))],
        ["$expr": false],
        ["$expr": 0],
        ["$expr": d(["$eq": a("$a", 1)])],
        ["_id": d(["$exists": false])],
        ["_id": d(["$exists": true, "$ne": 1])],
        ["_id": 1],
    ] as [BSONDocument]
)
func nonEmptyFilters(filter: BSONDocument) {
    #expect(!SafetyValidator.matchesEverything(filter))
}

@Test("empty-filter writes block agents and warn users", .spec("MCP-25", "EDT-06"))
func emptyFilterWrites() {
    let operations: [DatabaseOperation] = [
        .update(ns, filter: ["$and": a()], update: .document(["$set": d(["a": 1])]), multi: true),
        .delete(ns, filter: [:], multi: false),
        .replace(ns, filter: [:], replacement: ["a": 1]),
    ]
    for operation in operations {
        #expect(SafetyValidator.validate(operation, actor: agent).map(\.severity) == [.block])
        let user = SafetyValidator.validate(operation, actor: .user)
        #expect(user.map(\.severity) == [.warn])
        #expect(user.first?.code == .emptyFilterWrite)
        #expect(user.first?.path == "filter")
    }
    #expect(SafetyValidator.validate(.delete(ns, filter: ["a": 1], multi: true), actor: agent).isEmpty)
}

// MARK: - Agent limits (D5, tool limits)

@Test("agents can't drop or rename anything", .spec("MCP-31"))
func agentsCantDrop() {
    let operations: [DatabaseOperation] = [
        .dropIndex(ns, name: "a_1"), .dropCollection(ns), .dropDatabase("shop"),
        .renameCollection(ns, to: MongoNamespace(database: "shop", collection: "old")),
    ]
    for operation in operations {
        #expect(SafetyValidator.validate(operation, actor: agent).map(\.code) == [.forbiddenForAgents])
        #expect(SafetyValidator.validate(operation, actor: .user).isEmpty)
        #expect(operation.isDropOrRename)
    }
}

@Test("agents insert at most 100 documents per call")
func agentInsertLimit() {
    let docs = (0..<101).map { i -> BSONDocument in ["i": .int32(Int32(i))] }
    let tooMany = SafetyValidator.validate(.insert(ns, documents: docs), actor: agent)
    #expect(tooMany.map(\.code) == [.tooManyDocuments])
    #expect(tooMany.first?.message.contains("101") == true)
    #expect(SafetyValidator.validate(.insert(ns, documents: Array(docs.prefix(100))), actor: agent).isEmpty)
    #expect(SafetyValidator.validate(.insert(ns, documents: docs), actor: .user).isEmpty)
}

// MARK: - DatabaseOperation

@Test("operations know their namespace, database and whether they write")
func operationProperties() {
    let other = MongoNamespace(database: "shop", collection: "x")
    let cases: [(DatabaseOperation, isWrite: Bool)] = [
        (.find(ns, filter: [:]), false),
        (.count(ns, filter: [:]), false),
        (.distinct(ns, field: "a", filter: [:]), false),
        (.aggregate(ns, pipeline: [["$match": d([:])]]), false),
        (.aggregate(ns, pipeline: [["$out": "x"]]), true),
        (.insert(ns, documents: [[:]]), true),
        (.update(ns, filter: [:], update: .document([:]), multi: false), true),
        (.delete(ns, filter: [:], multi: false), true),
        (.replace(ns, filter: [:], replacement: [:]), true),
        (.createIndex(ns, keys: ["a": 1]), true),
        (.dropIndex(ns, name: "a"), true),
        (.dropCollection(ns), true),
        (.renameCollection(ns, to: other), true),
    ]
    for (operation, isWrite) in cases {
        #expect(operation.namespace == ns)
        #expect(operation.database == "shop")
        #expect(operation.isWrite == isWrite)
    }
    #expect(DatabaseOperation.dropDatabase("logs").namespace == nil)
    #expect(DatabaseOperation.dropDatabase("logs").database == "logs")
    #expect(!DatabaseOperation.find(ns, filter: [:]).isDropOrRename)
    #expect(agent.isAgent && !OperationActor.user.isAgent)
}

// MARK: - Always-true expressions (L2)

@Test(
    "an $expr that's true for every document matches everything",
    .spec("MCP-25"),
    arguments: [
        ["$expr": d(["$eq": a(1, 1)])],
        ["$expr": d(["$eq": a(1, 1.0)])],
        ["$expr": d(["$ne": a("a", "b")])],
        ["$expr": d(["$gte": a(2, 1)])],
        ["$expr": d(["$lte": a(.int64(1), 1.5)])],
        ["$expr": d(["$gt": a("b", "a")])],
        ["$expr": d(["$lt": a(false, true)])],
        ["$expr": d(["$eq": a(.null, .null)])],
        ["$expr": d(["$and": a(true, d(["$lt": a(1, 2)]))])],
        ["$expr": d(["$or": a(d(["$eq": a("$a", 1)]), true)])],
        ["$expr": d(["$not": a(false)])],
        ["$expr": d(["$not": 0])],
        ["$expr": d(["$eq": a("$a", "$a")])],
        ["$expr": d(["$gte": a(d(["$size": "$tags"]), d(["$size": "$tags"]))])],
        ["$expr": d(["$literal": 1])],
        ["$expr": d(["$eq": a(a(1, 2), a(1, 2))])],
        ["$expr": "text"],
        ["$expr": a(0)],
        ["$expr": d(["a": 1])],
        ["$expr": d(["$and": a()])],
        ["$or": a(d(["$expr": d(["$eq": a(1, 1)])]))],
        // An array or an object literal is truthy whatever it holds, field paths included.
        ["$expr": a("$b")],
        ["$expr": a()],
        ["$expr": d(["a": "$b"])],
        ["$expr": d(["a": d(["$size": "$tags"])])],
        ["$expr": d(["$and": a(a("$x"), d(["k": "$y"]))])],
        ["$expr": d(["$not": a(d(["$not": a(a("$x"))]))])],
        // The document itself, and the name of a type (never empty), are truthy for every document.
        ["$expr": "$$ROOT"],
        ["$expr": "$$CURRENT"],
        ["$expr": "$$NOW"],
        ["$expr": d(["$type": "$a"])],
        ["$expr": d(["$and": a(d(["$type": "$missing"]), "$$ROOT")])],
    ] as [BSONDocument]
)
func alwaysTrueExpressions(filter: BSONDocument) {
    #expect(SafetyValidator.matchesEverything(filter))
}

@Test(
    "expressions that depend on the document, are false, or aren't understood are real filters",
    .spec("MCP-25"),
    arguments: [
        ["$expr": d(["$eq": a(1, 2)])],
        ["$expr": d(["$ne": a(1, 1)])],
        ["$expr": d(["$gt": a(1, 1)])],
        ["$expr": d(["$eq": a("$a", "$b")])],
        ["$expr": d(["$gt": a("$a", "$a")])],
        ["$expr": d(["$eq": a(d(["$rand": d([:])]), d(["$rand": d([:])]))])],
        ["$expr": d(["$and": a(true, "$flag")])],
        ["$expr": d(["$and": a(false, "$flag")])],
        ["$expr": d(["$or": a(false, "$flag")])],
        ["$expr": d(["$or": a(false, 0)])],
        ["$expr": d(["$or": a()])],
        ["$expr": d(["$not": a(true)])],
        ["$expr": d(["$not": a("$a")])],
        ["$expr": d(["$not": a(1, 2)])],
        ["$expr": d(["$eq": a(1)])],
        ["$expr": d(["$eq": a("1", 1)])],
        ["$expr": d(["$eq": a(.decimal128(Decimal128("1") ?? Decimal128(low: 0, high: 0)), 1)])],
        ["$expr": d(["$eq": a(.int64(9_007_199_254_740_993), 9_007_199_254_740_992.0)])],
        ["$expr": d(["$lt": a(.double(.nan), 1)])],
        ["$expr": .decimal128(Decimal128("0") ?? Decimal128(low: 0, high: 0))],
        ["$expr": .null],
        ["$expr": "$active"],
        ["$expr": "$$ROOT.active"],
        ["$expr": d(["$unknown": a(1)])],
        ["$expr": d(["$not": a(a("$x"))])],
        ["$expr": d(["a": 1, "$eq": a(1, 1)])],
        ["$expr": d(["$literal": 0])],
    ] as [BSONDocument]
)
func realExpressions(filter: BSONDocument) {
    #expect(!SafetyValidator.matchesEverything(filter))
}

@Test("a write filtered by an always-true $expr is refused for agents like an empty filter", .spec("MCP-25"))
func alwaysTrueExprWritesAreBlocked() {
    let delete = DatabaseOperation.delete(ns, filter: ["$expr": d(["$eq": a(1, 1)])], multi: true)
    let findings = SafetyValidator.validate(delete, actor: agent)
    #expect(findings.contains { $0.code == .emptyFilterWrite && $0.severity == .block })
    // Deeply nested expressions stop being followed (and count as real filters) instead of recursing without end.
    var deep: BSONValue = true
    for _ in 0..<100 { deep = d(["$and": a(deep)]) }
    #expect(!SafetyValidator.matchesEverything(["$expr": deep]))
}

// MARK: - Filters the server matches to every document (MCP-25)

private func decimal(_ text: String) -> BSONValue { .decimal128(Decimal128(text) ?? Decimal128(low: 0, high: 0)) }

/// Each of these deleted every document of a collection on a real server.
private let serverMatchesEverything: [BSONDocument] = [
    ["$alwaysTrue": 1],
    ["$sampleRate": 1],
    ["_id": d(["$exists": "yes"])],
    ["_id": d(["$ne": .null])],
    ["_id": d(["$gt": .minKey])],
    ["$nor": a(d(["_id": d(["$exists": false])]))],
    ["$expr": d(["$toBool": 1])],
]

@Test(
    "filters the server matches to every document are recognised", .spec("MCP-25"),
    arguments: serverMatchesEverything + moreFiltersMatchingEverything
)
func serverWideFilters(filter: BSONDocument) {
    #expect(SafetyValidator.matchesEverything(filter))
}

private let moreFiltersMatchingEverything: [BSONDocument] = [
    ["$sampleRate": 1.0],
    ["$sampleRate": .int64(1)],
    ["$sampleRate": decimal("1.0")],
    // `$exists` is true for anything but false, a numeric zero, null and undefined.
    ["_id": d(["$exists": ""])],
    ["_id": d(["$exists": d([:])])],
    ["_id": d(["$exists": a()])],
    ["_id": d(["$exists": -1])],
    ["_id": d(["$exists": .double(.nan)])],
    ["_id": d(["$exists": decimal("0.5")])],
    ["_id": d(["$exists": .minKey])],
    ["_id": d(["$gte": .minKey])],
    ["_id": d(["$lt": .maxKey])],
    ["_id": d(["$lte": .maxKey])],
    ["_id": d(["$gt": .minKey, "$lt": .maxKey])],
    ["_id": d(["$not": d(["$exists": false])])],
    ["_id": d(["$not": d(["$in": a()])])],
    ["status": d(["$nin": a()])],
    ["status": d(["$not": d(["$in": a()])])],
    // A $nor of clauses that match nothing.
    ["$nor": a(d(["_id": d(["$exists": 0])]))],
    ["$nor": a(d(["_id": d(["$exists": .null])]), d(["_id": d(["$exists": .undefined])]))],
    ["$nor": a(d(["_id": d(["$exists": decimal("-0.00")])]))],
    ["$nor": a(d(["$alwaysFalse": 1]))],
    ["$nor": a(d(["$expr": false]), d(["$expr": d(["$eq": a(1, 2)])]))],
    ["$nor": a(d(["$expr": d(["$toBool": 0])]))],
    ["$nor": a(d(["$sampleRate": 0]))],
    ["$nor": a(d(["status": d(["$in": a()])]))],
    ["$nor": a(d(["_id": d(["$gt": .maxKey])]), d(["_id": d(["$lt": .minKey])]))],
    ["$nor": a(d(["a": 1, "$alwaysFalse": 1]))],
    ["$nor": a(d(["$or": a(d(["$alwaysFalse": 1]))]))],
    ["$nor": a(d(["$nor": a(d(["$alwaysTrue": 1]))]))],
    // $toBool and $literal of truthy constants ("false" is a string, so true).
    ["$expr": d(["$toBool": "false"])],
    ["$expr": d(["$toBool": a(1)])],
    ["$expr": d(["$toBool": d(["$literal": "yes"])])],
    ["$expr": d(["$toBool": "$$NOW"])],
    ["$expr": d(["$literal": "yes"])],
    ["$expr": decimal("1")],
    ["$expr": decimal("NaN")],
    ["$expr": decimal("-Infinity")],
    ["$jsonSchema": d([:])],
    // Combinations, with $comment.
    ["$comment": "x", "$alwaysTrue": 1],
    ["$comment": "x", "_id": d(["$ne": .null]), "$sampleRate": 1],
    ["$and": a(d(["$comment": "x"]), d(["_id": d(["$exists": 1])]))],
    ["$or": a(d(["a": 1]), d(["$alwaysTrue": 1]))],
]

@Test(
    "filters that match some documents, or none, are real filters", .spec("MCP-25"),
    arguments: [
        ["$alwaysFalse": 1],
        ["$sampleRate": 0.5],
        ["$sampleRate": 0],
        ["$sampleRate": "1"],
        ["$sampleRate": .double(.nan)],
        ["_id": d(["$exists": 0])],
        ["_id": d(["$exists": .int64(0)])],
        ["_id": d(["$exists": -0.0])],
        ["_id": d(["$exists": .null])],
        ["_id": d(["$exists": .undefined])],
        ["_id": d(["$exists": decimal("0E+3")])],
        ["_id": d(["$exists": true, "$in": a()])],
        ["_id": d(["$ne": 1])],
        ["_id": d(["$gt": .maxKey])],
        ["_id": d(["$gte": .maxKey])],
        ["_id": d(["$lt": .minKey])],
        ["_id": d(["$lte": .minKey])],
        ["_id": d(["$gt": 0])],
        ["_id": d(["$not": d(["$exists": true])])],
        ["_id": d(["$not": "x"])],
        ["_id": d([:])],
        ["_id": d(["a": 1])],
        // Only `_id` is in every document.
        ["status": d(["$exists": true])],
        ["status": d(["$ne": .null])],
        ["status": d(["$gt": .minKey])],
        ["status": d(["$in": a()])],
        ["status": d(["$nin": a("x")])],
        ["$nor": a(d(["_id": d(["$exists": false])]), d(["a": 1]))],
        ["$nor": a(d(["_id": d(["$exists": true])]))],
        ["$nor": a(d(["a": 1]))],
        ["$nor": a("x")],
        ["$nor": "x"],
        ["$or": a(d(["$alwaysFalse": 1]), d(["$sampleRate": 0]))],
        ["$or": a(1)],
        ["$expr": d(["$toBool": 0])],
        ["$expr": d(["$toBool": .null])],
        ["$expr": d(["$toBool": "$a"])],
        ["$expr": d(["$toBool": a(1, 2)])],
        ["$expr": d(["$literal": false])],
        ["$expr": decimal("-0")],
        ["$jsonSchema": d(["required": a("a")])],
        ["$comment": "x", "a": 1],
    ] as [BSONDocument]
)
func filtersThatSelect(filter: BSONDocument) {
    #expect(!SafetyValidator.matchesEverything(filter))
}

@Test("every filter that deleted a whole collection blocks agents' writes and warns users", .spec("MCP-25", "EDT-06"))
func serverWideFilterWrites() {
    for filter in serverMatchesEverything {
        let operations: [DatabaseOperation] = [
            .delete(ns, filter: filter, multi: true),
            .delete(ns, filter: filter, multi: false),
            .update(ns, filter: filter, update: .document(["$set": d(["a": 1])]), multi: true),
            .replace(ns, filter: filter, replacement: ["a": 1]),
        ]
        for operation in operations {
            let forAgent = SafetyValidator.validate(operation, actor: agent)
            #expect(forAgent.map(\.code) == [.emptyFilterWrite], "\(filter)")
            #expect(forAgent.map(\.severity) == [.block], "\(filter)")
            let forUser = SafetyValidator.validate(operation, actor: .user)
            #expect(forUser.map(\.code) == [.emptyFilterWrite] && forUser.map(\.severity) == [.warn], "\(filter)")
        }
    }
}

@Test("very deeply nested filters stop being followed and count as real filters", .spec("MCP-25"))
func deepFilters() {
    var nested: BSONDocument = ["$alwaysTrue": 1]
    for _ in 0..<100 { nested = ["$and": a(d(nested))] }
    #expect(!SafetyValidator.matchesEverything(nested))
    var condition: BSONValue = d(["$exists": false])
    for _ in 0..<100 { condition = d(["$not": condition]) }
    #expect(!SafetyValidator.matchesEverything(["_id": condition]))
    // A few levels are followed.
    #expect(SafetyValidator.matchesEverything(["$and": a(d(["$and": a(d(["$alwaysTrue": 1]))]))]))
}
