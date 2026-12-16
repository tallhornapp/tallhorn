import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private func stages(_ text: String) throws -> [BSONDocument] {
    try ShellParser().parseArray(text).compactMap { value in
        if case .document(let document) = value { return document }
        return nil
    }
}

private func operators(_ plan: PipelinePreviewPlan) -> [String] {
    plan.pipeline.map { $0.keys.first ?? "" }
}

@Test(
    "the sampler goes first, or after a leading $match or source stage",
    .spec("AGG-02"),
    arguments: [
        ("[]", ["$limit"], 0),
        ("[{ $sort: { a: 1 } }, { $match: { a: 1 } }]", ["$limit", "$sort", "$match"], 0),
        ("[{ $match: { a: 1 } }, { $sort: { a: 1 } }]", ["$match", "$limit", "$sort"], 1),
        (
            "[{ $geoNear: { near: [0, 0], distanceField: 'd' } }, { $match: {} }]", ["$geoNear", "$limit", "$match"],
            1
        ),
        ("[{ $search: { text: {} } }]", ["$search", "$limit"], 1),
        ("[{ $documents: [{ a: 1 }] }, { $project: { a: 1 } }]", ["$documents", "$limit", "$project"], 1),
        ("[{ $group: { _id: null } }, { $geoNear: {} }]", ["$limit", "$group", "$geoNear"], 0),
    ])
func samplerPlacement(pipeline: String, expected: [String], samplerIndex: Int) throws {
    let plan = PipelinePreview.plan(for: try stages(pipeline))
    #expect(operators(plan) == expected)
    #expect(plan.samplerIndex == samplerIndex)
    #expect(plan.pipeline[samplerIndex] == ["$limit": .int32(20)])
    #expect(plan.skippedWriteStages.isEmpty)
}

@Test("sample mode uses $sample and the configured size", .spec("AGG-02"))
func sampleMode() throws {
    let options = PipelinePreviewOptions(mode: .sample, sampleSize: 50)
    let plan = PipelinePreview.plan(for: try stages("[{ $match: { a: 1 } }]"), options: options)
    #expect(plan.pipeline == [["$match": .document(["a": .int32(1)])], ["$sample": .document(["size": .int32(50)])]])
    let limit = PipelinePreview.plan(for: [], options: PipelinePreviewOptions(sampleSize: 0))
    #expect(limit.pipeline == [["$limit": .int32(1)]])  // at least one document
    #expect(PipelinePreviewOptions().resultLimit == PipelinePreviewOptions.defaultSampleSize)
}

@Test("$out, $merge and stages containing them never run in a preview", .spec("AGG-03"))
func writeStagesStripped() throws {
    let plan = PipelinePreview.plan(
        for: try stages(
            """
            [{ $out: 'early' }, { $match: {} }, { $facet: { a: [{ $merge: { into: 'x' } }] } },
             { $lookup: { from: 'b', as: 'b', pipeline: [{ $out: 'c' }] } }, { $count: 'n' }, { $merge: 'x' }]
            """))
    #expect(operators(plan) == ["$match", "$limit", "$count"])
    #expect(plan.skippedWriteStages == ["$out", "$facet", "$lookup", "$merge"])
}

@Test("a stage's preview runs its enabled predecessors and itself", .spec("AGG-02"))
func draftPreviewPlans() throws {
    let draft = PipelineDraft(stages: [
        PipelineStage(operator: "$match", body: "{ a: 1 }"),
        PipelineStage(operator: "$skip", body: "1", isEnabled: false),
        PipelineStage(operator: "$project", body: "{ a: 1 }"),
        PipelineStage(operator: "$out", body: "'x'"),
        PipelineStage(operator: "$sort", body: "{ a: }"),
    ])
    let ids = draft.stages.map(\.id)
    let options = PipelinePreviewOptions(sampleSize: 5)
    #expect(
        try operators(#require(draft.previewPlan(through: ids[0], options: options)).get()) == ["$match", "$limit"])
    // A disabled stage previews its input.
    #expect(try operators(#require(draft.previewPlan(through: ids[1])).get()) == ["$match", "$limit"])
    #expect(
        try operators(#require(draft.previewPlan(through: ids[2])).get()) == ["$match", "$limit", "$project"])
    let out = try #require(draft.previewPlan(through: ids[3])).get()
    #expect(out.skippedWriteStages == ["$out"] && operators(out) == ["$match", "$limit", "$project"])
    guard case .failure(let error)? = draft.previewPlan(through: ids[4]) else {
        Issue.record("expected an error")
        return
    }
    #expect(error.stageID == ids[4])
    #expect(draft.previewPlan(through: UUID()) == nil)
}
