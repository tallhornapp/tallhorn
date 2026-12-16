import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let en = Locale(identifier: "en_US")

/// A captured explain from `Fixtures/Explain` (mongosh syntax as `ShellSyntax` rendered it).
private func fixture(_ name: String) throws -> BSONDocument {
    let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "Fixtures/Explain"))
    return try ShellParser().parseDocument(String(contentsOf: url, encoding: .utf8))
}

private func summary(_ name: String) throws -> ExplainSummary {
    ExplainSummarizer.summarize(try fixture(name), locale: en)
}

private func parse(_ text: String) throws -> ExplainSummary {
    ExplainSummarizer.summarize(try ShellParser().parseDocument(text), locale: en)
}

private let statusCreatedAt: BSONDocument = ["status": 1, "createdAt": -1]

// MARK: - Captured from MongoDB 8.0 (replica set)

@Test("an index scan find: chain, index, counts and the one-line plan", .spec("EXP-01"))
func capturedIndexScan() throws {
    let s = try summary("v8-replset-find_ixscan")
    #expect(s.stages == ["LIMIT", "FETCH", "IXSCAN"])
    #expect(
        s.access
            == .indexScan(
                name: "status_1_createdAt_-1", keyPattern: statusCreatedAt, direction: .forward, isMultiKey: false))
    #expect(s.access.indexName == "status_1_createdAt_-1")
    #expect(s.indexesUsed == ["status_1_createdAt_-1"])
    #expect(s.keysExamined == 12 && s.docsExamined == 12 && s.returned == 12 && s.matched == 12)
    #expect(s.executionTimeMillis == 0)
    #expect(s.rejectedPlanCount == 0)
    #expect(!s.hasBlockingSort)
    #expect(s.examinedPerReturned == 1)
    #expect(s.planDescription == "IXSCAN {status: 1, createdAt: -1}")
    #expect(s.verdict == .init(rating: .good, reasons: ["Uses the index status_1_createdAt_-1"]))
    #expect(s.hasExecutionStats && s.shards.isEmpty && s.pipelineStages.isEmpty && s.errorMessage == nil)
}

@Test("a collection scan that reads 1,000 documents to return 9 is poor", .spec("EXP-01"))
func capturedCollectionScan() throws {
    let s = try summary("v8-replset-find_collscan")
    #expect(s.stages == ["COLLSCAN"])
    #expect(s.access == .collectionScan && s.access.indexName == nil)
    #expect(s.indexesUsed.isEmpty)
    #expect(s.docsExamined == 1_000 && s.keysExamined == 0 && s.returned == 9)
    #expect(s.planDescription == "COLLSCAN")
    #expect(s.verdict.rating == .poor)
    #expect(s.verdict.reasons == ["COLLSCAN over 1,000 documents to return 9"])
}

@Test("a sort no index supports is a blocking sort", .spec("EXP-01"))
func capturedBlockingSort() throws {
    let s = try summary("v8-replset-find_sort_collscan")
    #expect(s.stages == ["SORT", "COLLSCAN"])
    #expect(s.hasBlockingSort)
    #expect(s.planDescription == "COLLSCAN + SORT")
    // Returns 5 of 1,000 read, but the sort needs every document: still poor, both reasons listed.
    #expect(s.verdict.rating == .poor)
    #expect(
        s.verdict.reasons == [
            "COLLSCAN over 1,000 documents to return 5", "Sorts in memory: no index supports the sort order",
        ])
}

@Test("rejected plans are counted; a SORT only in a rejected plan isn't blocking", .spec("EXP-01"))
func capturedRejectedPlans() throws {
    let sorted = try summary("v8-replset-find_sort_nokey")
    #expect(sorted.rejectedPlanCount == 1)
    #expect(!sorted.hasBlockingSort)
    #expect(sorted.indexesUsed == ["n_1_status_1"])

    let rejected = try summary("v8-replset-find_rejected")
    #expect(rejected.rejectedPlanCount >= 1)
    #expect(rejected.returned == 300 && rejected.keysExamined == 334)
    #expect(rejected.verdict.rating == .good)
}

@Test("multikey index scans, _id lookups and empty scans", .spec("EXP-01"))
func capturedOtherAccesses() throws {
    let multikey = try summary("v8-replset-find_multikey")
    guard case .indexScan(let name, let pattern, _, let isMultiKey) = multikey.access else {
        Issue.record("expected an index scan, got \(multikey.access)")
        return
    }
    #expect(name == "tags_1" && pattern == ["tags": 1] && isMultiKey)

    let byID = try summary("v8-replset-find_idhack")
    #expect(byID.access == .idHack && byID.stages == ["EXPRESS_IXSCAN"])
    #expect(byID.indexesUsed == ["_id_"])
    #expect(byID.planDescription == "IDHACK")
    #expect(byID.verdict.reasons == ["Looks up a single document by _id"])

    let empty = try summary("v8-replset-find_eof")
    #expect(empty.returned == 0 && empty.examinedPerReturned == 0)
    #expect(empty.verdict.rating == .good)
}

@Test("SBE aggregations pushed down entirely: the plan comes from winningPlan.queryPlan", .spec("EXP-01"))
func capturedSlotBasedAggregation() throws {
    let s = try summary("v8-replset-agg_match_group")
    #expect(s.stages == ["GROUP", "PROJECTION_COVERED", "IXSCAN"])
    #expect(s.indexesUsed == ["status_1_createdAt_-1"])
    #expect(s.returned == 1)
    // 334 keys fed the $group: the ratio is measured against them, not the single group.
    #expect(s.matched == 334 && s.examinedPerReturned == 1)
    #expect(s.verdict.rating == .good)
    #expect(s.pipelineStages.isEmpty)

    let classic = try summary("v8-replset-agg_match_project")
    #expect(classic.stages == ["PROJECTION_SIMPLE", "FETCH", "IXSCAN"])
    #expect(classic.returned == 50)
}

@Test("aggregations with a $cursor stage: the query layer, then the pipeline's own stages", .spec("EXP-01"))
func capturedCursorAggregations() throws {
    let count = try summary("v8-replset-agg_count")
    #expect(count.stages == ["GROUP", "COLLSCAN"])
    #expect(count.pipelineStages == ["$project"])
    #expect(count.access == .collectionScan)
    #expect(count.returned == 1 && count.matched == 1_000 && count.docsExamined == 1_000)
    // Counting a whole collection has to read all of it: fair, not poor.
    #expect(
        count.verdict == .init(rating: .fair, reasons: ["Reads the whole collection: no index supports this filter"]))

    let grouped = try summary("v8-replset-agg_group_unindexed")
    #expect(grouped.pipelineStages == ["$sort"])
    #expect(grouped.hasBlockingSort)
    #expect(grouped.returned == 1_000)
    #expect(grouped.planDescription == "COLLSCAN + SORT")

    let lookup = try summary("v8-replset-agg_lookup")
    #expect(lookup.stages.first == "EQ_LOOKUP")
    #expect(lookup.returned == 3)
    #expect(lookup.access != .collectionScan)
}

// MARK: - Captured from MongoDB 8.0 (sharded cluster, one shard)

@Test("sharded finds: the router stage, per-shard summaries, and the router's totals", .spec("EXP-01"))
func capturedShardedFind() throws {
    let s = try summary("v8-sharded-find_ixscan")
    #expect(s.stages == ["SINGLE_SHARD", "LIMIT", "FETCH", "IXSCAN"])
    #expect(s.shards.count == 1)
    #expect(s.shards[0].name.hasPrefix("replSet-"))
    #expect(s.shards[0].summary.returned == 12)
    #expect(s.shards[0].summary.planDescription == "IXSCAN {status: 1, createdAt: -1}")
    #expect(s.returned == 12 && s.keysExamined == 12 && s.docsExamined == 12)
    #expect(s.planDescription == "IXSCAN {status: 1, createdAt: -1}")

    let scan = try summary("v8-sharded-find_collscan")
    #expect(scan.access == .collectionScan && scan.verdict.rating == .poor)
}

@Test("sharded aggregations: a shards document keyed by shard name", .spec("EXP-01"))
func capturedShardedAggregation() throws {
    let s = try summary("v8-sharded-agg_match_group")
    #expect(s.shards.count == 1)
    #expect(s.stages == ["GROUP", "PROJECTION_COVERED", "IXSCAN"])
    #expect(s.keysExamined == 334 && s.matched == 334 && s.returned == 1)

    let sorted = try summary("v8-sharded-agg_group_unindexed")
    #expect(sorted.hasBlockingSort && sorted.pipelineStages == ["$sort"])
    #expect(sorted.shards[0].summary.docsExamined == 1_000)
}

// MARK: - Hand-written shapes (MongoDB 4.4–7.0, per the server docs)

@Test("4.4 classic find: SORT over COLLSCAN, rejected plans, large numbers grouped", .spec("EXP-01"))
func classicFind44() throws {
    let s = try parse(
        """
        { queryPlanner: { plannerVersion: 1, namespace: "shop.orders",
            winningPlan: { stage: "SORT", sortPattern: { total: -1 }, memLimit: 104857600, type: "simple",
              inputStage: { stage: "COLLSCAN", filter: { status: { $eq: "A" } }, direction: "forward" } },
            rejectedPlans: [ { stage: "FETCH" }, { stage: "FETCH" } ] },
          executionStats: { executionSuccess: true, nReturned: 12, executionTimeMillis: 38,
            totalKeysExamined: 0, totalDocsExamined: 10000,
            executionStages: { stage: "SORT", nReturned: 12, inputStage: { stage: "COLLSCAN", nReturned: 12 } } },
          serverInfo: { version: "4.4.29" }, ok: 1 }
        """)
    #expect(s.rejectedPlanCount == 2)
    #expect(s.executionTimeMillis == 38)
    #expect(s.verdict.reasons.first == "COLLSCAN over 10,000 documents to return 12")
    #expect(s.planDescription == "COLLSCAN + SORT")
}

@Test("4.4 aggregation: classic $cursor with COUNT_SCAN, then pipeline stages", .spec("EXP-01"))
func countScanAggregation44() throws {
    let s = try parse(
        """
        { stages: [
            { $cursor: { queryPlanner: { winningPlan: { stage: "COUNT", inputStage: { stage: "COUNT_SCAN",
                keyPattern: { status: 1 }, indexName: "status_1", isMultiKey: false } }, rejectedPlans: [] },
              executionStats: { nReturned: 0, executionTimeMillis: 2, totalKeysExamined: 501, totalDocsExamined: 0,
                executionStages: { stage: "COUNT", nReturned: 0, inputStage: { stage: "COUNT_SCAN" } } } },
              nReturned: NumberLong(1), executionTimeMillisEstimate: NumberLong(1) },
            { $group: { _id: null, n: { $sum: 1 } }, nReturned: NumberLong(1), executionTimeMillisEstimate: NumberLong(3) }
          ], ok: 1 }
        """)
    #expect(s.access == .countScan(name: "status_1", keyPattern: ["status": 1]))
    #expect(s.access.indexName == "status_1")
    #expect(s.pipelineStages == ["$group"])
    #expect(s.returned == 1 && s.executionTimeMillis == 3)
    #expect(s.planDescription == "COUNT_SCAN {status: 1}")
    #expect(s.verdict.reasons == ["Counts from the index status_1"])
}

@Test("6.0/7.0 SBE find: queryPlan tree, lower-case execution stages, backward multikey scan", .spec("EXP-01"))
func slotBasedFind60() throws {
    let s = try parse(
        """
        { explainVersion: "2",
          queryPlanner: { winningPlan: {
              queryPlan: { stage: "FETCH", planNodeId: 2, inputStage: { stage: "IXSCAN", planNodeId: 1,
                keyPattern: { tags: 1.0 }, indexName: "tags_1", isMultiKey: true, direction: "backward" } },
              slotBasedPlan: { slots: "$$RESULT=s11", stages: "[2] nlj ..." } },
            rejectedPlans: [ { queryPlan: { stage: "COLLSCAN" } } ] },
          executionStats: { nReturned: 2, executionTimeMillis: 4, totalKeysExamined: 900, totalDocsExamined: 900,
            executionStages: { stage: "nlj", inputStage: { stage: "ixseek", nReturned: 900 } } } }
        """)
    #expect(s.stages == ["FETCH", "IXSCAN"])
    #expect(s.access == .indexScan(name: "tags_1", keyPattern: ["tags": 1.0], direction: .backward, isMultiKey: true))
    #expect(s.planDescription == "IXSCAN {tags: 1}")
    #expect(s.rejectedPlanCount == 1)
    // 450 keys per document returned.
    #expect(s.verdict == .init(rating: .poor, reasons: ["Examines 450 keys or documents for each document returned"]))
}

@Test("a ratio between 10 and 100 is fair", .spec("EXP-01"))
func fairRatio() throws {
    let s = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "FETCH", inputStage: { stage: "IXSCAN", indexName: "a_1",
            keyPattern: { a: 1 } } } },
          executionStats: { nReturned: 10, totalKeysExamined: 250, totalDocsExamined: 250, executionTimeMillis: 1 } }
        """)
    #expect(s.examinedPerReturned == 25)
    #expect(s.verdict.rating == .fair)
}

@Test("sharded find over two shards with different plans: totals from the router, worst access wins", .spec("EXP-01"))
func twoShardMerge() throws {
    let s = try parse(
        """
        { queryPlanner: { mongosPlannerVersion: 1, winningPlan: { stage: "SHARD_MERGE", shards: [
            { shardName: "rs0", winningPlan: { stage: "FETCH", inputStage: { stage: "IXSCAN", indexName: "a_1",
                keyPattern: { a: 1 } } }, rejectedPlans: [ {} ] },
            { shardName: "rs1", winningPlan: { stage: "COLLSCAN" }, rejectedPlans: [] } ] } },
          executionStats: { nReturned: 40, executionTimeMillis: 70, totalKeysExamined: 20, totalDocsExamined: 5020,
            executionStages: { stage: "SHARD_MERGE", shards: [
              { shardName: "rs1", executionSuccess: true, nReturned: 20, executionTimeMillis: 70,
                totalKeysExamined: 0, totalDocsExamined: 5000, executionStages: { stage: "COLLSCAN" } },
              { shardName: "rs0", executionSuccess: true, nReturned: 20, executionTimeMillis: 3,
                totalKeysExamined: 20, totalDocsExamined: 20, executionStages: { stage: "FETCH" } } ] } } }
        """)
    #expect(s.shards.map(\.name) == ["rs0", "rs1"])
    #expect(s.shards[0].summary.docsExamined == 20)  // matched by shard name, not position
    #expect(s.shards[1].summary.docsExamined == 5_000)
    #expect(s.stages == ["SHARD_MERGE", "FETCH", "IXSCAN"])
    #expect(s.access == .collectionScan)
    #expect(s.indexesUsed == ["a_1"])
    #expect(s.rejectedPlanCount == 1)
    #expect(s.returned == 40 && s.docsExamined == 5_020 && s.executionTimeMillis == 70)
    #expect(s.planDescription == "IXSCAN {a: 1} | COLLSCAN")
    #expect(s.verdict.rating == .poor)
}

@Test("sharded aggregation over two shards: totals are summed and the slowest shard sets the time", .spec("EXP-01"))
func twoShardAggregation() throws {
    let s = try parse(
        """
        { mergeType: "mongos", splitPipeline: { shardsPart: [], mergerPart: [] }, shards: {
            a: { queryPlanner: { winningPlan: { stage: "IDHACK" } },
                 executionStats: { nReturned: 1, executionTimeMillis: 1, totalKeysExamined: 1, totalDocsExamined: 1 } },
            b: { queryPlanner: { winningPlan: { stage: "EOF" } },
                 executionStats: { nReturned: 0, executionTimeMillis: 4, totalKeysExamined: 0, totalDocsExamined: 0 } },
            c: "not a document" } }
        """)
    #expect(s.shards.map(\.name) == ["a", "b"])
    #expect(s.access == .idHack)
    #expect(s.returned == 1 && s.keysExamined == 1 && s.executionTimeMillis == 4)
    #expect(s.planDescription == "IDHACK | EOF")
}

@Test("shards without plans or stats don't invent numbers; unnamed shards get a position", .spec("EXP-01"))
func sparseShards() throws {
    let s = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "SHARD_MERGE", shards: [
            { winningPlan: { stage: "EOF" } }, 42, { winningPlan: { stage: "EOF" } } ] } } }
        """)
    #expect(s.shards.map(\.name) == ["Shard 1", "Shard 3"])
    #expect(s.access == .eof)
    #expect(s.returned == nil && s.keysExamined == nil && s.executionTimeMillis == nil)
    #expect(!s.hasExecutionStats && s.examinedPerReturned == nil)
    #expect(s.planDescription == "EOF")
    #expect(s.verdict.reasons == ["Nothing can match, so nothing is read"])

    let unknownShards = ExplainSummarizer.summarize(["shards": ["x": ["foo": 1]]], locale: en)
    #expect(unknownShards.access == .unknown(stage: nil))
}

@Test("OR over two index scans, text search, and geo scans", .spec("EXP-01"))
func branchingAndSpecialIndexes() throws {
    let or = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "SUBPLAN", inputStage: { stage: "FETCH", inputStage: { stage: "OR",
            inputStages: [ { stage: "IXSCAN", indexName: "a_1", keyPattern: { a: 1 } },
                           { stage: "IXSCAN", indexName: "b_1", keyPattern: { b: 1 } },
                           { stage: "IXSCAN", indexName: "a_1", keyPattern: { a: 1 } } ] } } } } }
        """)
    #expect(or.stages == ["SUBPLAN", "FETCH", "OR", "IXSCAN", "IXSCAN", "IXSCAN"])
    #expect(or.indexesUsed == ["a_1", "b_1"])
    #expect(or.access.indexName == "a_1")

    let text = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "TEXT_MATCH", inputStage: { stage: "TEXT_OR", inputStage: {
            stage: "IXSCAN", indexName: "body_text", keyPattern: { _fts: "text", _ftsx: 1 } } } } } }
        """)
    #expect(text.planDescription == #"IXSCAN {_fts: "text", _ftsx: 1}"#)

    let geo = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "GEO_NEAR_2DSPHERE", indexName: "loc_2dsphere",
            keyPattern: { loc: "2dsphere" } } } }
        """)
    #expect(
        geo.access
            == .indexScan(
                name: "loc_2dsphere", keyPattern: ["loc": "2dsphere"], direction: .forward, isMultiKey: false))
}

@Test("a failed execution is poor and carries the server's message", .spec("EXP-01"))
func failedExecution() throws {
    let s = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "SORT", inputStage: { stage: "IXSCAN", indexName: "a_1",
            keyPattern: { a: 1 } } } },
          executionStats: { executionSuccess: false, errorMessage: "Sort exceeded memory limit",
            nReturned: 0, totalKeysExamined: 5, totalDocsExamined: 5 } }
        """)
    #expect(s.errorMessage == "Sort exceeded memory limit")
    #expect(s.verdict.rating == .poor)
    #expect(s.verdict.reasons.first == "The query failed on the server: Sort exceeded memory limit")

    let silent = try parse("{ executionStats: { executionSuccess: false } }")
    #expect(silent.errorMessage == "The server stopped the query.")

    let routerFailure = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "SHARD_MERGE", shards: [ { winningPlan: { stage: "EOF" } } ] } },
          executionStats: { executionSuccess: false, errorMessage: "operation exceeded time limit" } }
        """)
    #expect(routerFailure.errorMessage == "operation exceeded time limit")
}

@Test("queryPlanner-only explains, execution-only trees, and unknown shapes", .spec("EXP-01"))
func partialShapes() throws {
    let planOnly = try parse(#"{ queryPlanner: { winningPlan: { stage: "COLLSCAN" } } }"#)
    #expect(!planOnly.hasExecutionStats)
    #expect(planOnly.verdict.rating == .fair)

    let executionOnly = try parse(
        """
        { executionStats: { nReturned: 3, totalKeysExamined: 3, totalDocsExamined: 3,
          executionStages: { stage: "fetch", inputStage: { stage: "ixseek", indexName: "n_1" } } } }
        """)
    #expect(executionOnly.stages == ["FETCH", "IXSEEK"])
    #expect(executionOnly.access.indexName == "n_1")
    #expect(executionOnly.planDescription == "IXSCAN n_1")

    let search = try parse(#"{ stages: [ { $search: { text: {} }, nReturned: NumberLong(4) }, { $limit: 4 } ] }"#)
    #expect(search.access == .unknown(stage: "$search"))
    #expect(search.returned == nil)  // the last stage has no count
    #expect(search.verdict == .init(rating: .good, reasons: []))

    let nothing = ExplainSummarizer.summarize([:], locale: en)
    #expect(nothing.access == .unknown(stage: nil))
    #expect(nothing.planDescription == "UNKNOWN")
    #expect(!nothing.hasExecutionStats)

    let odd = try parse(#"{ queryPlanner: { winningPlan: { stage: "MYSTERY", keyPattern: 7 } } }"#)
    #expect(odd.access == .unknown(stage: "MYSTERY"))
    #expect(odd.planDescription == "MYSTERY")

    let mistyped = try parse(#"{ stages: 5, queryPlanner: { winningPlan: { stage: 5 }, rejectedPlans: 1 } }"#)
    #expect(mistyped.stages == ["?"] && mistyped.rejectedPlanCount == 0)
}

@Test("$lookup stages add the foreign collection's work to the totals", .spec("EXP-01"))
func lookupTotals() throws {
    let s = try parse(
        """
        { stages: [
            { $cursor: { queryPlanner: { winningPlan: { stage: "COLLSCAN" } },
              executionStats: { nReturned: 2, totalKeysExamined: 0, totalDocsExamined: 2, executionTimeMillis: 9 } } },
            { $lookup: { from: "b" }, totalDocsExamined: NumberLong(200), totalKeysExamined: NumberLong(7),
              nReturned: NumberLong(2), executionTimeMillisEstimate: NumberLong(5) } ] }
        """)
    #expect(s.docsExamined == 202 && s.keysExamined == 7)
    #expect(s.executionTimeMillis == 9)  // the $cursor's own time is larger than the last stage's estimate

    let foreignOnly = try parse(
        #"{ stages: [ { $documents: [] }, { $lookup: {}, totalDocsExamined: 3, totalKeysExamined: 1 } ] }"#)
    #expect(foreignOnly.docsExamined == 3 && foreignOnly.keysExamined == 1)
}

@Test("key patterns render compactly; odd keys are quoted and odd values rendered as shell values", .spec("EXP-01"))
func compactKeyPatterns() {
    #expect(ExplainSummarizer.compact(["a.b": 1, "$**": 1, "c": .int64(-1)]) == "{a.b: 1, $**: 1, c: -1}")
    #expect(ExplainSummarizer.compact(["with space": 1.5]) == #"{"with space": 1.5}"#)
    #expect(ExplainSummarizer.compact(["": .bool(true)]) == #"{"": true}"#)
    #expect(ExplainSummarizer.integer(.double(.nan)) == nil)
    #expect(ExplainSummarizer.integer(.double(3)) == 3)
    #expect(ExplainSummarizer.integer("7") == nil)
}

@Test("key-pattern numbers too big for an integer show as doubles instead of crashing", .spec("EXP-01"))
func compactHugeKeyValues() {
    #expect(ExplainSummarizer.compact(["a": .double(1e19)]) == "{a: 1e+19}")
    #expect(ExplainSummarizer.compact(["a": .double(-1e300), "b": .double(-1)]) == "{a: -1e+300, b: -1}")
    #expect(ExplainSummarizer.compact(["a": .double(9.2e18)]) == "{a: 9200000000000000000}")
    #expect(ExplainSummarizer.compact(["a": .double(-0.0)]) == "{a: 0}")
}

@Test("ratings order and have titles")
func ratings() {
    #expect(ExplainSummary.Rating.good < .fair && .fair < .poor)
    #expect(ExplainSummary.Rating.allCases.map(\.title) == ["Good", "Fair", "Poor"])
    #expect(ExplainAccess.eof.indexName == nil)
    #expect(ExplainAccess.idHack.indexName == "_id_")
}

@Test("per-shard counters too big to add saturate instead of crashing", .spec("EXP-01"))
func shardCountersSaturate() throws {
    let shard = """
        { queryPlanner: { winningPlan: { stage: "COLLSCAN" } },
          executionStats: { nReturned: 1, totalKeysExamined: NumberLong("9223372036854775807"), totalDocsExamined: 2,
                            executionStages: { stage: "COLLSCAN" } } }
        """
    let s = try parse("{ shards: { a: \(shard), b: \(shard) } }")
    #expect(s.shards.count == 2)
    #expect(s.keysExamined == .max)
    #expect(s.docsExamined == 4)
}

@Test("a server's absurd stage times and counters never crash the summary", .spec("EXP-01"))
func hostileCountersDontTrap() throws {
    let min = #"NumberLong("-9223372036854775808")"#
    let max = #"NumberLong("9223372036854775807")"#
    // Stage times: a parent at the minimum under positive children, children that overflow when added, and a
    // pipeline stage at the minimum after a positive one.
    let plan = try parse(
        """
        { stages: [
            { $cursor: { queryPlanner: { winningPlan: { stage: "FETCH", inputStage: { stage: "IXSCAN" } } },
              executionStats: { nReturned: 1, executionTimeMillis: 2, totalKeysExamined: 1, totalDocsExamined: 1,
                executionStages: { stage: "OR", executionTimeMillisEstimate: \(min), inputStages: [
                    { stage: "IXSCAN", executionTimeMillisEstimate: \(max) },
                    { stage: "IXSCAN", executionTimeMillisEstimate: \(max) } ] } } },
              nReturned: NumberLong(1), executionTimeMillisEstimate: \(max) },
            { $group: { _id: null }, nReturned: NumberLong(1), executionTimeMillisEstimate: \(min) }
          ], ok: 1 }
        """)
    #expect(!plan.planStages.isEmpty && plan.planStages.allSatisfy { ($0.ownMillis ?? 0) >= 0 })
    #expect(plan.planStages.first { $0.name == "$group" }?.ownMillis == 0)
    #expect(plan.planStages.first { $0.name == "OR" }?.ownMillis == 0)

    // A documents-per-result ratio no Int64 holds.
    let ratio = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "COLLSCAN" } },
          executionStats: { nReturned: 0, totalKeysExamined: 0, totalDocsExamined: \(max),
                            executionStages: { stage: "COLLSCAN" } } }
        """)
    #expect(ratio.docsExamined == .max && !ratio.verdict.reasons.isEmpty)
}

// MARK: - Plan flow

private typealias Stage = ExplainSummary.PlanStage

@Test("the plan flow of an index scan: each stage with what it read and passed on, top first", .spec("EXP-01"))
func planFlowOfAnIndexScan() throws {
    let s = try summary("v8-replset-find_ixscan")
    #expect(
        s.planStages == [
            Stage(name: "LIMIT", detail: "12", returned: 12, ownMillis: 0),
            Stage(name: "FETCH", returned: 12, docsExamined: 12, ownMillis: 0),
            Stage(name: "IXSCAN", detail: "status_1_createdAt_-1", returned: 12, keysExamined: 12, ownMillis: 0),
        ])
}

@Test("a blocking sort shows its order and the memory it held; a collection scan its filter", .spec("EXP-01"))
func planFlowOfASortAndAScan() throws {
    let sort = try summary("v8-replset-find_sort_collscan").planStages
    #expect(sort.map(\.name) == ["SORT", "COLLSCAN"])
    #expect(sort[0].detail == "{createdAt: 1, x: 1}" && sort[0].sortedBytes == 987 && sort[0].returned == 5)
    #expect(sort[1].docsExamined == 1000 && sort[1].returned == 1000)
    let scan = try #require(try summary("v8-replset-find_collscan").planStages.first)
    #expect(scan.name == "COLLSCAN" && scan.detail.hasPrefix("{createdAt: { $gt: ISODate("))
}

@Test(
    "a slot-based plan has no per-stage numbers: the totals go to the top, the scan and the fetch",
    .spec("EXP-01"))
func planFlowOfSlotBasedAggregations() throws {
    let grouped = try summary("v8-replset-agg_group_unindexed")
    #expect(grouped.planStages.map(\.name) == ["$sort", "GROUP", "COLLSCAN"])
    #expect(grouped.planStages[0].detail == "{c: -1}")  // `$sort`'s keys, not its `sortKey` wrapper
    #expect(grouped.planStages[2].docsExamined == 1000)
    let covered = try summary("v8-replset-agg_match_group").planStages
    #expect(covered.map(\.name) == ["GROUP", "PROJECTION_COVERED", "IXSCAN"])
    #expect(covered[2].keysExamined == 334 && covered[2].docsExamined == nil)
    let lookup = try summary("v8-replset-agg_lookup").planStages
    #expect(lookup.first { $0.name == "EQ_LOOKUP" }?.detail == "orders · n_1_status_1")
}

@Test("sharded plans differ per shard, so there's no single flow", .spec("EXP-01"))
func shardedPlansHaveNoFlow() throws {
    #expect(try summary("v8-sharded-find_ixscan").planStages.isEmpty)
}

@Test(
    "each stage's own time is its estimate less its inputs'; branches go one level deeper; spills are flagged",
    .spec("EXP-01"))
func planFlowTimesBranchesAndSpills() throws {
    let s = try parse(
        """
        { queryPlanner: { winningPlan: { stage: "SORT" } },
          executionStats: { nReturned: 20, executionTimeMillis: 38, totalKeysExamined: 40, totalDocsExamined: 40,
            executionStages: { stage: "SORT", nReturned: 20, executionTimeMillisEstimate: 27, usedDisk: true,
              totalDataSizeSorted: 6460, sortPattern: { total: -1 },
              inputStage: { stage: "FETCH", nReturned: 40, executionTimeMillisEstimate: 20, docsExamined: 40,
                inputStage: { stage: "OR", nReturned: 40, executionTimeMillisEstimate: 12,
                  inputStages: [
                    { stage: "IXSCAN", nReturned: 25, executionTimeMillisEstimate: 7, keysExamined: 25,
                      indexName: "a_1", keyPattern: { a: 1 }, isMultiKey: true },
                    { stage: "IXSCAN", nReturned: 15, executionTimeMillisEstimate: 4, keysExamined: 15,
                      indexName: "b_1", keyPattern: { b: 1 } } ] } } } } }
        """)
    #expect(s.planStages.map(\.name) == ["SORT", "FETCH", "OR", "IXSCAN", "IXSCAN"])
    #expect(s.planStages.map(\.depth) == [0, 0, 0, 1, 1])
    #expect(s.planStages.map(\.ownMillis) == [7, 8, 1, 7, 4])
    #expect(s.planStages[0].spilledToDisk && s.planStages[0].sortedBytes == 6460)
    #expect(s.planStages[3].isMultiKey && !s.planStages[4].isMultiKey)
}

@Test("an aggregation's own stages sit on top, each timed apart from the stages before it", .spec("EXP-01"))
func pipelineStagesAreTimedApart() throws {
    let s = try parse(
        """
        { stages: [
            { $cursor: {
                queryPlanner: { winningPlan: { stage: "COLLSCAN" } },
                executionStats: { nReturned: 100, executionTimeMillis: 5, totalDocsExamined: 100,
                  executionStages: { stage: "COLLSCAN", nReturned: 100, executionTimeMillisEstimate: 5,
                    docsExamined: 100 } } } },
            { $group: { _id: "$status", n: { $sum: 1 } }, nReturned: 5, executionTimeMillisEstimate: 9 },
            { $sort: { sortKey: { n: -1 } }, nReturned: 5, executionTimeMillisEstimate: 9, usedDisk: false } ] }
        """)
    #expect(s.planStages.map(\.name) == ["$sort", "$group", "COLLSCAN"])
    #expect(s.planStages.map(\.ownMillis) == [0, 4, 5])
    #expect(s.planStages[1].detail == "{_id: \"$status\", n: { $sum: 1 }}")
    #expect(s.planStages[0].returned == 5 && s.planStages[2].docsExamined == 100)
}
