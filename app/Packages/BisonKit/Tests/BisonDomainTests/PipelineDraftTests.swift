import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

/// Stages without their ids, for comparing drafts across a parse.
private func shape(_ draft: PipelineDraft) -> [String] {
    draft.stages.map { "\($0.isEnabled ? "on" : "off") \($0.operator) \($0.body)" }
}

private func stage(_ op: String, _ body: String, enabled: Bool = true) -> PipelineStage {
    PipelineStage(operator: op, body: body, isEnabled: enabled)
}

// MARK: - Editing

@Test("stages are added after a stage or at the end, removed, and enabled or disabled", .spec("AGG-01"))
func editingStages() {
    var draft = PipelineDraft()
    let match = PipelineStage.template("$match")
    let limit = PipelineStage.template("$limit")
    let sort = PipelineStage.template("$sort")
    draft.insert(match)
    draft.insert(limit)
    draft.insert(sort, after: match.id)
    draft.insert(PipelineStage.template("$nope"), after: UUID())  // unknown anchor: appended
    #expect(draft.stages.map(\.operator) == ["$match", "$sort", "$limit", "$nope"])
    #expect(draft.stages.last?.body == "{}")
    #expect(draft[limit.id]?.body == "10" && draft.index(of: sort.id) == 1 && draft[UUID()] == nil)

    draft.setEnabled(false, for: sort.id)
    draft.setBody("5", for: limit.id)
    draft.setEnabled(false, for: UUID())
    draft.setBody("x", for: UUID())
    #expect(draft.enabledStages.map(\.operator) == ["$match", "$limit", "$nope"])
    #expect(draft[limit.id]?.body == "5")

    draft.remove(draft.stages[3].id)
    draft.remove(UUID())
    #expect(draft.stages.count == 3)
}

@Test("moving stages follows the List onMove convention", .spec("AGG-01"))
func movingStages() {
    let ops = ["$a", "$b", "$c", "$d"]
    func moved(_ offsets: IndexSet, _ destination: Int) -> [String] {
        var draft = PipelineDraft(stages: ops.map { stage($0, "1") })
        draft.move(fromOffsets: offsets, toOffset: destination)
        return draft.stages.map(\.operator)
    }
    #expect(moved([0], 2) == ["$b", "$a", "$c", "$d"])
    #expect(moved([3], 0) == ["$d", "$a", "$b", "$c"])
    #expect(moved([0, 2], 4) == ["$b", "$d", "$a", "$c"])
    #expect(moved([1], 99) == ["$a", "$c", "$d", "$b"])
    #expect(moved([9], 0) == ops)
}

@Test("changing the operator swaps an untouched template but keeps typed text", .spec("AGG-01", "AGG-05"))
func changingOperator() throws {
    var draft = PipelineDraft(stages: [.template("$match"), stage("$match", "{ a: 1 }"), stage("$project", " ")])
    let ids = draft.stages.map(\.id)
    draft.setOperator("$limit", for: ids[0])
    draft.setOperator("$sort", for: ids[1])
    draft.setOperator("$count", for: ids[2])
    draft.setOperator("$custom", for: ids[2])  // unknown operator: the body stays
    draft.setOperator("$x", for: UUID())
    #expect(shape(draft) == ["on $limit 10", "on $sort { a: 1 }", "on $custom \"count\""])
}

// MARK: - Compiling

@Test("the enabled stages compile to exact BSON; disabled stages are left out", .spec("AGG-01"))
func compilesEnabledStages() throws {
    let draft = PipelineDraft(stages: [
        stage("$match", "{ total: NumberLong('9007199254740993') } // big"),
        stage("$limit", "5", enabled: false),
        stage("$count", "'n'"),
    ])
    let pipeline = try draft.compile().get()
    #expect(pipeline.count == 2)
    #expect(pipeline[0][path: "$match.total"] == .int64(9_007_199_254_740_993))
    #expect(pipeline[1] == ["$count": .string("n")])
}

@Test("every stage error is reported with its body range", .spec("AGG-01"))
func compileErrors() throws {
    let draft = PipelineDraft(stages: [
        stage("$match", "{ a: }"),
        stage("$limit", "   "),
        stage("match", "{}"),
        stage("$sort", "{ b: 1 ", enabled: false),
    ])
    let failure = try #require(draft.compile().failureValue)
    #expect(failure.errors.map(\.stageID) == draft.stages.prefix(3).map(\.id))
    #expect(failure.errors[0].range == 5..<6)
    #expect(failure.errors[1].message.contains("$limit") && failure.errors[1].range == 0..<3)
    #expect(failure.errors[2].range == 0..<0)
    // `errors()` also checks disabled stages.
    #expect(draft.errors().count == 4)
    #expect(PipelineDraft(stages: [stage("$limit", "1")]).errors().isEmpty)
}

@Test("stage operator names are validated")
func operatorNames() {
    #expect(StageOperator.isValidName("$match") && StageOperator.isValidName("$set_2"))
    #expect(!StageOperator.isValidName("$") && !StageOperator.isValidName("match"))
    #expect(!StageOperator.isValidName("$ma tch") && !StageOperator.isValidName("$mätch"))
}

@Test("every known operator has a unique name, a summary and a template that compiles", .spec("AGG-01", "AGG-05"))
func operatorCatalog() throws {
    let names = StageOperator.all.map(\.name)
    #expect(Set(names).count == names.count)
    for name in [
        "$match", "$project", "$addFields", "$set", "$unset", "$group", "$sort", "$limit", "$skip", "$lookup",
        "$unwind", "$count", "$facet", "$bucket", "$bucketAuto", "$sortByCount", "$replaceRoot", "$replaceWith",
        "$sample", "$graphLookup", "$unionWith", "$densify", "$fill", "$setWindowFields", "$geoNear", "$out",
        "$merge", "$documents", "$redact", "$search",
    ] {
        let op = try #require(StageOperator.named(name), "\(name) missing")
        #expect(!op.summary.isEmpty && op.id == name)
        #expect(throws: Never.self) { try PipelineDraft.compile(.template(name)).get() }
    }
    #expect(StageOperator.named("$out")?.isWriteStage == true && StageOperator.named("$merge")?.isWriteStage == true)
    #expect(StageOperator.named("$match")?.isWriteStage == false)
    #expect(StageOperator.named("$geoNear")?.mustBeFirst == true && StageOperator.named("$sort")?.mustBeFirst == false)
    #expect(StageOperator.named("$search")?.isAtlasOnly == true && StageOperator.named("$nope") == nil)
}

// MARK: - Raw text (AGG-07)

@Test("raw text renders one stage per element with disabled stages commented out", .spec("AGG-07"))
func rendersRawText() {
    let draft = PipelineDraft(stages: [
        stage("$match", "{ status: \"paid\" }"),
        stage("$limit", "5", enabled: false),
        stage("$group", "{\n  _id: \"$customer\",\n\n  n: { $sum: 1 }\n}"),
        stage("$sort", "{ n: -1 } // most first", enabled: false),
    ])
    #expect(
        draft.rawText == """
            [
              { $match: { status: "paid" } },
              // { $limit: 5 },
              { $group: {
                _id: "$customer",

                n: { $sum: 1 }
              } },
              // { $sort: { n: -1 } // most first
              // }
            ]
            """)
    #expect(PipelineDraft().rawText == "[]")
    #expect(PipelineDraft(stages: [stage("odd key", "1")]).rawText == "[\n  { \"odd key\": 1 }\n]")
}

@Test("raw text round-trips stages, bodies, comments and disabled flags", .spec("AGG-07"))
func rawRoundTrip() throws {
    let drafts: [PipelineDraft] = [
        PipelineDraft(),
        PipelineDraft(stages: [stage("$limit", "1", enabled: false)]),
        PipelineDraft(stages: [
            stage("$match", "{\n  a: 1, // why\n  /* note */ b: [1,\n    2]\n}"),
            stage("$limit", "5", enabled: false),
            stage("$skip", "2", enabled: false),
            stage("$project", "{ x: 1 } // trailing"),
            stage("$group", "{\n\t_id: \"$x\"\n}", enabled: false),
            stage("$count", "'n'"),
            stage("$unset", "[\"a\"] /* last */", enabled: false),
        ]),
    ]
    for draft in drafts {
        let parsed = try PipelineDraft(rawText: draft.rawText)
        #expect(shape(parsed) == shape(draft))
        #expect(parsed.rawText == draft.rawText)
        #expect(try parsed.compile().get() == draft.compile().get())
    }
}

@Test("JSON and Compass-style pipelines parse into stages", .spec("AGG-07"))
func parsesCompassStyle() throws {
    let json = try PipelineDraft(rawText: #"[{"$match": {"a": 1}}, {"$limit": 5}]"#)
    #expect(shape(json) == [#"on $match {"a": 1}"#, "on $limit 5"])

    let compass = """
        [
          {
            $match: {
              status: "A"
            }
          },
          {
            $group: { _id: "$cust", total: { $sum: "$amount" } },
          },
        ]
        """
    let parsed = try PipelineDraft(rawText: compass)
    #expect(
        shape(parsed) == [
            "on $match {\n    status: \"A\"\n  }", "on $group { _id: \"$cust\", total: { $sum: \"$amount\" } }",
        ])
    // Formatting settles after one pass: the rendered text parses back to the same stages.
    #expect(shape(try PipelineDraft(rawText: parsed.rawText)) == shape(parsed))
    #expect(try PipelineDraft(rawText: "  ").stages.isEmpty)
}

@Test("commenting a stage out in raw text disables it; prose comments are dropped", .spec("AGG-07"))
func commentsInRawText() throws {
    let text = """
        // Orders per customer
        [
          // only paid orders:
          { $match: { paid: true } }, // the filter
        //{ $limit: 10 },
          /* { $skip: 1 }, { $sort: { a: 1 } } */
          // 42
          // {}
          // { a: 1 }
          // { $bad: }
          { $count: "n" } // done
          // { $sample: { size: 3 } }
        ]
        // after
        """
    let draft = try PipelineDraft(rawText: text)
    #expect(
        shape(draft) == [
            "on $match { paid: true }", "off $limit 10", "off $skip 1", "off $sort { a: 1 }", "on $count \"n\"",
            "off $sample { size: 3 }",
        ])
}

@Test("Tallhorn's own disabled stages come back from raw text even when their body doesn't parse", .spec("AGG-07"))
func disabledStagesSurviveRawText() throws {
    let draft = PipelineDraft(stages: [
        stage("$match", "{ status: \"paid\" }"),
        stage("$project", "{ a: }", enabled: false),
        stage("$group", "{\n  _id: \"$x\",\n  n: { $sum:\n}", enabled: false),
        stage("$limit", "", enabled: false),
        stage("match", "{ a: 1 }", enabled: false),
        stage("$sort", "{ b: 1 } // newest", enabled: false),
        stage("$count", "'n'"),
        stage("$project", "{ a: }", enabled: false),
    ])
    let disabled = draft.stages.filter { !$0.isEnabled }
    let parsed = try PipelineDraft(rawText: draft.rawText, restoring: disabled)
    #expect(shape(parsed) == shape(draft))
    #expect(parsed.rawText == draft.rawText)
    #expect(Set(parsed.stages.map(\.id)).count == parsed.stages.count)  // fresh ids, even for the repeated stage
    #expect(try parsed.compile().get() == draft.compile().get())

    // Re-indented comments still count; text edited in raw mode is the user's and is parsed like any comment.
    let indented = try PipelineDraft(
        rawText: draft.rawText.replacingOccurrences(of: "\n  //", with: "\n      //"), restoring: disabled)
    #expect(shape(indented) == shape(draft))
    let edited = try PipelineDraft(
        rawText: draft.rawText.replacingOccurrences(of: "// { $limit:  },", with: "// { $limit: 3 },"),
        restoring: disabled)
    #expect(shape(edited)[3] == "off $limit 3")
    // Without the stages to restore, a disabled stage that doesn't parse is prose, as for any other comment.
    #expect(
        shape(try PipelineDraft(rawText: draft.rawText)) == [
            "on $match { status: \"paid\" }", "off $sort { b: 1 } // newest", "on $count 'n'",
        ])
}

@Test("raw text errors point at the problem", .spec("AGG-07"))
func rawTextErrors() {
    func error(_ text: String) -> PipelineParseError? {
        do {
            _ = try PipelineDraft(rawText: text)
            return nil
        } catch {
            return error
        }
    }
    #expect(error("[{ $match: { a: } }]")?.range == 16..<17)
    #expect(error("{ $match: {} }")?.message.contains("array") == true)
    #expect(error("[{ $match: {} }, 5]")?.range == 17..<18)
    #expect(error("[{ $match: {}, $limit: 1 }]")?.range == 1..<26)
    #expect(error("[{ $match: {}, $match: {} }]")?.range == 1..<27)  // duplicate keys collapse in BSON
    #expect(error("[{ match: {} }]")?.message.contains("stage operator") == true)
    #expect(error("[{}]")?.range == 1..<3)
    #expect(error("[{ $limit: 1 }]") == nil)
}

extension Result {
    fileprivate var failureValue: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

// QA F-M8-4: Add Stage put a new $out before $sort, and nothing said $out must come last.
@Test("$out and $merge stay last: added at the end, flagged anywhere else", .spec("AGG-01", "AGG-03"))
func writeStagesLast() throws {
    var draft = PipelineDraft(stages: [stage("$match", "{}"), stage("$sort", "{ a: 1 }")])
    let first = draft.stages[0].id
    draft.insert(PipelineStage.template("$out"), after: first)
    #expect(draft.stages.map(\.operator) == ["$match", "$sort", "$out"])
    let out = try #require(draft.stages.last?.id)
    draft.insert(PipelineStage.template("$limit"), after: out)  // after the write stage: goes before it
    #expect(draft.stages.map(\.operator) == ["$match", "$sort", "$limit", "$out"])
    #expect(draft.errors().isEmpty)

    let misplaced = PipelineDraft(stages: [stage("$out", "'copy'"), stage("$limit", "5")])
    guard case .failure(let failure) = misplaced.compile() else {
        Issue.record("a $out before $limit compiled")
        return
    }
    #expect(failure.errors.map(\.message) == ["$out works only as the last stage: move it to the end."])
    #expect(misplaced.errors().map(\.stageID) == [misplaced.stages[0].id])
    // A disabled stage after it doesn't count.
    let disabledAfter = PipelineDraft(stages: [stage("$merge", "{ into: 'x' }"), stage("$limit", "5", enabled: false)])
    #expect((try? disabledAfter.compile().get()) != nil)
}

// QA F-M8-6: notes and half-stages in comments vanished on switching to Stages.
@Test("comments that are no stage are reported as what switching to Stages drops", .spec("AGG-07"))
func droppedComments() {
    let text = """
        [
          { $match: {} },
          // a note about the next stage
          // { $skip: 5 },
          { $limit: 5 }
        ]
        """
    let dropped = PipelineDraft.droppedComments(in: text)
    #expect(dropped.count == 1)
    let units = Array(text.utf16)
    #expect(dropped.first.map { String(decoding: units[$0], as: UTF16.self) } == "// a note about the next stage")
    #expect(
        PipelineDraft.droppedComments(in: PipelineDraft(stages: [stage("$skip", "5", enabled: false)]).rawText).isEmpty)
    #expect(PipelineDraft.droppedComments(in: "[ { $match: ").isEmpty)  // doesn't parse: nothing to say yet
    // Before or after the array, and inside a stage before its operator, too (QA review D6).
    let around = "// monthly report\n[ { // why\n $match: {} } ] // end"
    let units2 = Array(around.utf16)
    #expect(
        PipelineDraft.droppedComments(in: around).map { String(decoding: units2[$0], as: UTF16.self) }
            == ["// monthly report", "// why", "// end"])
    // A comment inside a stage's body stays with it.
    #expect(PipelineDraft.droppedComments(in: "[ { $match: { a: 1 } // kept\n } ]").isEmpty)
}
