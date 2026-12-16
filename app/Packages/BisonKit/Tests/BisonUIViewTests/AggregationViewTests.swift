import AppKit
import BSONCore
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

@MainActor
@Test(
    "the aggregation builder: stages with previews, and raw text", .tags(.snapshot), .spec("AGG-01", "AGG-02", "AGG-07")
)
func aggregationBuilder() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = AggregationModel(
        namespace: MongoNamespace(database: "qa_shop", collection: "orders"), client: client, clock: TestClock())
    #expect(
        model.open(
            pipelineText:
                "[\n{ $match: { status: 'paid' } },\n{ $project: { status: 1, total: 1 } },\n// { $limit: 5 }\n]"))
    model.selectedStageID = model.draft.stages[1].id
    await model.refreshPreviews()
    let preview = model.previews[model.draft.stages[1].id]?.result.value ?? []
    let view = AggregationView(model: model, initialGrid: DocumentGrid.build(from: preview, revision: 1))
    assertHostedSnapshot(
        of: view, size: CGSize(width: 1000, height: 520), appearance: .light,
        as: .image(precision: 0.99, perceptualPrecision: 0.98), named: "stages")
    #expect(model.setRawMode(true))
    assertHostedSnapshot(
        of: AggregationView(model: model), size: CGSize(width: 1000, height: 420), appearance: .dark,
        as: .image(precision: 0.99, perceptualPrecision: 0.98), named: "raw")
}

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func snapshot(_ view: some View, _ name: String, height: CGFloat = 360, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: CGSize(width: 1000, height: height), appearance: .light,
        as: .image(precision: 0.99, perceptualPrecision: 0.98), named: name, testName: testName)
}

@MainActor
private func aggregation(_ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(), resultLimit: Int = 50)
    async throws -> AggregationModel
{
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    return AggregationModel(namespace: orders, client: client, resultLimit: resultLimit, clock: TestClock())
}

@MainActor
@Test(
    "results: not run yet, truncated results, running with Cancel, cancelled, and failed", .tags(.snapshot),
    .spec("AGG-03", "AGG-04"))
func aggregationResults() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await aggregation(connector, resultLimit: 3)
    #expect(model.open(pipelineText: "[{ $match: { status: 'paid' } }, { $project: { status: 1, total: 1 } }]"))
    snapshot(AggregationView(model: model), "notRun")

    connector.holdNextAggregate()
    let running = Task { await model.runFull() }
    try await waitWhile { !connector.isHoldingAggregate }
    #expect(model.results.isLoading)
    snapshot(AggregationView(model: model), "running")
    model.cancelRun()
    await running.value
    #expect(model.wasCancelled && model.results.value == nil)
    snapshot(AggregationView(model: model), "cancelled")

    await model.runFull()
    let result = try #require(model.results.value)
    #expect(result.isTruncated && result.documents.count == 3)
    let grid = DocumentGrid.build(from: result.documents, revision: 1)
    snapshot(AggregationView(model: model, initialGrid: grid), "truncated")

    connector.failAggregate(
        with: Problem(title: "Pipeline failed", message: "Unknown stage.", recoverySuggestion: "Check the stage names.")
    )
    await model.runFull()
    #expect(model.results.problem?.title == "Pipeline failed")
    snapshot(AggregationView(model: model), "failed")
}

@MainActor
@Test(
    "stage errors, preview badges, skipped write stages and an empty preview", .tags(.snapshot),
    .spec("AGG-01", "AGG-02"))
func aggregationStageStates() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await aggregation(connector)
    #expect(model.open(pipelineText: "[{ $match: { status: 'nope' } }, { $limit: 5 }, { $out: 'copy' }]"))
    let stages = model.draft.stages
    model.selectedStageID = stages[2].id
    await model.refreshPreviews()
    let preview = try #require(model.previews[stages[2].id])
    #expect(preview.skippedWriteStages == ["$out"] && preview.result.value?.isEmpty == true)
    snapshot(AggregationView(model: model), "skippedAndEmpty")

    model.setBody("{ $limit: ", for: stages[1].id)
    model.setBody("{ status: 'paid' }", for: stages[0].id)
    connector.failAggregate(with: Problem(title: "Preview failed", message: "denied"))
    await model.refreshPreviews()
    #expect(model.stageErrors[stages[1].id] != nil)
    #expect(model.previews[stages[0].id]?.result.problem?.title == "Preview failed")
    // The server's words at the stage it refused; the stages after it wait (QA F-M8-1).
    #expect(model.previewProblem(for: stages[0].id)?.message == "denied")
    #expect(model.previews[stages[2].id]?.blockedByStage == 1 && model.previewProblem(for: stages[2].id) == nil)
    snapshot(AggregationView(model: model), "errors")
}

@MainActor
@Test(
    "raw text with a parse error, and a $out run waiting for confirmation", .tags(.snapshot), .spec("AGG-03", "AGG-07"))
func aggregationRawErrorAndConfirm() async throws {
    let model = try await aggregation()
    #expect(model.setRawMode(true))
    model.rawText = "[ { $match: { status: } } ]"
    await model.runFull()
    #expect(model.rawError != nil)
    snapshot(AggregationView(model: model), "rawError", height: 300)

    #expect(model.open(pipelineText: "[{ $match: {} }, { $out: 'copy' }]"))
    #expect(model.writesToCollection)
    await model.runFull()
    #expect(model.gate.pending != nil)  // writing to a collection asks first
    _ = snapshotHost(AggregationView(model: model), size: CGSize(width: 1000, height: 300), appearance: .light)
    model.gate.cancel()
    #expect(model.gate.pending == nil && model.results.value == nil)
}

@Test("the aggregation split keeps both panes at least their minimum width")
func splitClamp() {
    // Room for both: the proposed width stands.
    #expect(ResizableSplit<EmptyView, EmptyView>.clamp(400, total: 900, minLeading: 300, minTrailing: 260) == 400)
    // Too narrow a stages pane, or too narrow a results pane.
    #expect(ResizableSplit<EmptyView, EmptyView>.clamp(100, total: 900, minLeading: 300, minTrailing: 260) == 300)
    #expect(ResizableSplit<EmptyView, EmptyView>.clamp(800, total: 900, minLeading: 300, minTrailing: 260) == 639)
    // Narrower than both minimums: the stages pane keeps its minimum.
    #expect(ResizableSplit<EmptyView, EmptyView>.clamp(200, total: 400, minLeading: 300, minTrailing: 260) == 300)
}

@Test("dragging the separator changes the stages pane's share, within both minimums")
func splitDrag() {
    let split = ResizableSplit(
        fraction: .constant(0.5), minLeading: 300, minTrailing: 260, leading: { EmptyView() },
        trailing: { EmptyView() })
    #expect(split.dragged(from: 500, by: 100, total: 1000) == 0.6)
    #expect(split.dragged(from: 500, by: -400, total: 1000) == 0.3)  // stops at the stages minimum
    #expect(split.dragged(from: 500, by: 400, total: 1000) == 0.739)  // stops at the results minimum
    #expect(split.dragged(from: 500, by: 100, total: 0) == 0.5)  // not laid out yet: unchanged
}

@MainActor
@Test("results copy as exact documents in every format, never the grid's previews", .spec("DOC-06"))
func aggregationCopy() async throws {
    let model = try await aggregation()
    #expect(model.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    await model.runFull()
    let documents = try #require(model.results.value?.documents)
    #expect(AggregationView.copyText([0], of: documents, as: .shell) == DocumentCopyFormat.shell.render([documents[0]]))
    #expect(
        AggregationView.copyText([0, 999], of: documents, as: .json) == DocumentCopyFormat.json.render([documents[0]]))
    #expect(AggregationView.copyText([0], of: [], as: .tsv).isEmpty)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let menu = AggregationView.resultMenu(for: [0, 1], documents: documents, pasteboard: pasteboard)
    #expect(menu.map(\.title) == DocumentCopyFormat.allCases.map { "Copy as \($0.title)" })
    for (item, format) in zip(menu, DocumentCopyFormat.allCases) {
        item.action([0, 1])
        #expect(pasteboard.string(forType: .string) == format.render(Array(documents[0...1])))
    }
}

@MainActor
@Test("every change to the results bumps their revision, so the grid rebuilds for same-sized results", .spec("AGG-04"))
func resultsRevisionGrows() async throws {
    let model = try await aggregation()
    #expect(model.open(pipelineText: "[{ $match: { status: 'paid' } }]"))
    let start = model.resultsRevision
    await model.runFull()
    let first = model.resultsRevision
    #expect(first > start)
    await model.runFull()  // the same number of documents again
    #expect(model.resultsRevision > first)
}

// QA F-M8-2, F-M8-3: a failed run read "Not run yet"; a $out run read "0 documents".
@Test("the status line says Failed, and what a write run wrote to", .spec("AGG-03", "AGG-04"))
func aggregationStatusLines() {
    let ns = MongoNamespace(database: "qa_shop", collection: "orders")
    func status(_ results: Loadable<AggregationResult>, cancelled: Bool = false) -> String {
        AggregationView.status(of: results, wasCancelled: cancelled, in: ns)
    }
    #expect(status(.failed(Problem(title: "x", message: "y"))) == "Failed")
    #expect(status(.idle) == "Not run yet" && status(.idle, cancelled: true) == "Cancelled")
    let wrote = AggregationResult(
        documents: [], duration: .milliseconds(53),
        writeTargets: [
            NamespaceReference(
                namespace: MongoNamespace(database: "qa_shop", collection: "m8_out"), access: .write, stage: "$out",
                path: "pipeline[1].$out"),
            NamespaceReference(
                namespace: MongoNamespace(database: "archive", collection: "orders"), access: .write, stage: "$merge",
                path: "pipeline[2].$merge"),
        ])
    #expect(status(.loaded(wrote)) == "Wrote to “m8_out” and “archive.orders” · 53 ms")
}
