import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteEditor
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")
private let size = CGSize(width: 1000, height: 420)

/// An aggregation of `namespace` opened on `pipeline`, without stage previews (they'd run aggregates of their own).
@MainActor
private func aggregation(
    _ pipeline: String, _ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(),
    on namespace: MongoNamespace = orders
) async throws -> AggregationModel {
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = AggregationModel(namespace: namespace, client: client, clock: TestClock())
    model.isAutoPreviewEnabled = false
    #expect(model.open(pipelineText: pipeline, runsPreviews: false))
    return model
}

@MainActor
@Test("Run runs the whole pipeline, and Cancel stops a long run", .spec("AGG-03", "AGG-04"), .timeLimit(.minutes(3)))
func runAndCancel() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await aggregation("[{ $match: { status: 'paid' } }]", connector)
    let view = await hostView(AggregationView(model: model), size: size, appearance: .light)
    connector.holdNextAggregate()
    press(AXID.Aggregation.run, in: view)
    await yieldUntil { connector.isHoldingAggregate }
    #expect(model.results.isLoading)
    await settle(view)
    press(label: "Cancel", in: view)
    try await waitUntil { !model.results.isLoading }
    #expect(model.wasCancelled && model.results.value == nil)
    connector.releaseAggregate()

    await settle(view)
    press(AXID.Aggregation.run, in: view)
    try await waitUntil { model.results.value != nil }
    #expect(model.results.value?.documents.count == 48)
}

@MainActor
@Test("a pipeline that finds nothing says there are no documents", .spec("AGG-04"), .timeLimit(.minutes(3)))
func emptyResults() async throws {
    let model = try await aggregation("[{ $match: { status: 'nope' } }]")
    await model.runFull()
    #expect(model.results.value?.documents.isEmpty == true)
    let view = await hostView(AggregationView(model: model), size: size, appearance: .light)
    #expect(shows("No Documents", in: view))
    #expect(hostedElement(AXID.Aggregation.output, in: view) == nil)
}

@MainActor
@Test(
    "the toolbar explains the pipeline in a sheet and opens its export", .spec("EXP-01", "IO-01"),
    .timeLimit(.minutes(3)))
func explainAndExportPipeline() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.setExplainResult(["queryPlanner": ["winningPlan": ["stage": "COLLSCAN"]], "ok": 1])
    let namespace = MongoNamespace(database: "qa_shop", collection: "only_\(UUID().uuidString.prefix(8))")
    let model = try await aggregation("[{ $match: { status: 'paid' } }]", connector, on: namespace)
    let view = await hostView(AggregationView(model: model), size: size, appearance: .light)
    var before = openWindows()
    press(label: "Explain", in: view)
    try await waitUntil { model.presentedExplain != nil }
    await yieldUntil { !connector.calls.explains.isEmpty }
    await settle(view)
    #expect(presented(containing: AXID.Explain.sheet, showing: namespace.description, since: before) != nil)
    model.presentedExplain = nil
    await settle(view)

    before = openWindows()
    press(label: "Export", in: view)
    await settle(view)
    #expect(presented(containing: AXID.Export.sheet, showing: namespace.collection, since: before) != nil)
}

@MainActor
@Test(
    "clicking into a stage's editor selects that stage, so Add Stage goes after the one being edited", .spec("AGG-01"),
    .timeLimit(.minutes(3)))
func editingAStageSelectsIt() async throws {
    let model = try await aggregation("[{ $match: { status: 'paid' } }, { $sort: { total: -1 } }]")
    #expect(model.selectedStageID == model.draft.stages[0].id)
    let view = await hostView(AggregationView(model: model), size: size, appearance: .light)
    func editors(in view: NSView) -> [CodeFieldTextView] {
        view.subviews.flatMap { ($0 as? CodeFieldTextView).map { [$0] } ?? editors(in: $0) }
    }
    let sortEditor = try #require(editors(in: view).first { $0.accessibilityLabel() == "$sort" })
    view.window?.makeFirstResponder(sortEditor)
    #expect(model.selectedStageID == model.draft.stages[1].id)
    model.selectedStageID = model.addStage("$limit", after: model.selectedStageID)
    #expect(model.draft.stages.map(\.operator) == ["$match", "$sort", "$limit"])
}
