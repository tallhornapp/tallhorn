import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let sample = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
private let production = ConnectionProfile(name: "Prod", uri: "mongodb://prod", environment: .production)
private let size = CGSize(width: 1_120, height: 720)

/// A builder on the sample orders of `connection`, started, with `configure` applied and its preview run.
@MainActor
private func builder(
    on connection: ConnectionProfile = sample, connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(),
    _ configure: (WidgetBuilderModel) -> Void = { _ in }
) async -> WidgetBuilderModel {
    let workspace = WorkspaceModel(connections: [connection], connector: connector)
    var draft = WidgetDraft()
    draft.database = "qa_shop"
    draft.collection = "orders"
    let builder = WidgetBuilderModel(
        draft: draft, workspace: workspace, resolve: { _ in connection.id }, clock: TestClock(),
        now: { Date(timeIntervalSince1970: 1_767_225_600) })
    await builder.start()
    configure(builder)
    builder.schedulePreview(immediately: true)
    await builder.previewSettled()
    return builder
}

@MainActor
private func sheet(_ builder: WidgetBuilderModel) async -> NSView {
    await hostView(WidgetBuilderSheet(builder: builder, save: {}, cancel: {}), size: size, appearance: .light)
}

/// The middle pane alone (what the widget shows, and how), on `tab`.
@MainActor
private func encodePane(_ builder: WidgetBuilderModel, tab: BuilderEncodePane.Tab = .encode) async -> NSView {
    await hostView(
        BuilderEncodePane(builder: builder, initialTab: tab), size: CGSize(width: 340, height: 600), appearance: .light)
}

@MainActor
@Test(
    "a type tile chooses what the widget shows, and Query ⇄ Build switches how it's made", .spec("DSH-08"),
    .timeLimit(.minutes(3)))
func typeTilesAndMode() async throws {
    let built = await builder { $0.setCategory("status") }
    let view = await sheet(built)
    press(AXID.Dashboard.Editor.type(WidgetType.pie.rawValue), in: view)
    #expect(built.type == .pie)
    await settle(view)
    selectSegment("Query", in: view)
    #expect(!built.draft.isBuilt)
    #expect(built.draft.query.contains("$group"))  // the build, written as its pipeline
    await settle(view)
    selectSegment("Build", in: view)
    #expect(built.draft.isBuilt && built.draft.chart.dimension?.field == "status")
}

@MainActor
@Test(
    "a sampled field's menu puts it on a channel or adds a filter for it", .spec("DSH-08"), .timeLimit(.minutes(3)))
func fieldRowMenu() async throws {
    let built = await builder()
    #expect(built.type == .bar)
    let view = await sheet(built)
    let menu = contextMenu(on: AXID.Dashboard.Editor.fieldRow("status"), in: view)
    #expect(titles(of: menu) == ["Use as Category", "Add as Value", "Use as Series", "Add Filter"])
    choose("Use as Category", in: menu)
    #expect(built.draft.chart.dimension?.field == "status")
    choose("Use as Series", in: menu)
    #expect(built.draft.chart.series?.field == "status")
    choose("Add Filter", in: menu)
    #expect(built.draft.chart.filters.map(\.field) == ["status"])
    let total = contextMenu(on: AXID.Dashboard.Editor.fieldRow("total"), in: view)
    choose("Add as Value", in: total)
    #expect(built.draft.chart.measures.map(\.field) == ["total"])
}

@MainActor
@Test(
    "a filter's values are ticked or typed in, and its Remove takes the filter away", .spec("DSH-08"),
    .timeLimit(.minutes(3)))
func filterCardControls() async throws {
    let built = await builder {
        $0.setCategory("status")
        $0.addFilter("status")
    }
    let offered = built.filterValues(for: "status")
    #expect(offered.contains("\"paid\"") && offered.contains("\"new\""))
    let view = await encodePane(built, tab: .filter)
    // A value the sample didn't offer is typed in.
    submit(typeText("'archived'", into: AXID.Dashboard.Editor.addValue, in: view))
    #expect(built.draft.chart.filters.first?.condition == .oneOf(["'archived'"]))
    await settle(view)
    press(label: "paid", in: view)
    #expect(built.draft.chart.filters.first?.condition == .oneOf(["'archived'", "\"paid\""]))
    await settle(view)
    press(label: "archived", in: view)  // ticked again: off
    #expect(built.draft.chart.filters.first?.condition == .oneOf(["\"paid\""]))
    await settle(view)
    press(label: "Remove", in: view)
    #expect(built.draft.chart.filters.isEmpty)
}

@MainActor
@Test("a value typed after ticking others keeps the ticked ones", .spec("DSH-08"), .timeLimit(.minutes(3)))
func typedValueKeepsTickedOnes() async throws {
    let built = await builder {
        $0.setCategory("status")
        $0.addFilter("status")
    }
    let view = await encodePane(built, tab: .filter)
    press(label: "paid", in: view)
    #expect(built.draft.chart.filters.first?.condition == .oneOf(["\"paid\""]))
    await settle(view)
    submit(typeText("'archived'", into: AXID.Dashboard.Editor.addValue, in: view))
    #expect(built.draft.chart.filters.first?.condition == .oneOf(["\"paid\"", "'archived'"]))
}

@MainActor
@Test("a table's column is removed from its well", .spec("DSH-08"), .timeLimit(.minutes(3)))
func removeTableColumn() async throws {
    let built = await builder {
        $0.type = .table
        $0.setRawField("userEmail", at: 0)
        $0.setRawField("total", at: 1)
    }
    let view = await encodePane(built)
    press(label: "Remove", in: view)  // the first column's
    #expect(built.draft.chart.fields == ["total"])
}

@MainActor
@Test(
    "on production the builder samples and previews right away, like anywhere else", .spec("DSH-05", "DSH-08"),
    .timeLimit(.minutes(3)))
func productionBuilderRunsAtOnce() async throws {
    let built = await builder(on: production)
    try await waitUntil { built.schema.value != nil }
    let view = await sheet(built)
    #expect(!shows("Run on “Prod” to see its fields.", in: view))
}

@MainActor
@Test("a collection that couldn't be sampled says why in the field list", .spec("DSH-08"), .timeLimit(.minutes(3)))
func sampleFailureShown() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failSample(with: Problem(title: "Couldn't sample the collection", message: "denied"))
    let built = await builder(connector: connector)
    #expect(built.schema.problem?.title == "Couldn't sample the collection")
    // Opening the sheet samples again (and fails again): the list then says why.
    let sampled = connector.calls.samples.count
    let view = await sheet(built)
    await yieldUntil { connector.calls.samples.count != sampled }
    try await waitUntil { built.schema.problem != nil }
    await settle(view)
    #expect(shows("Couldn't sample the collection", in: view))
}

@MainActor
@Test(
    "the pipeline under the preview opens, and Edit as Query continues from it", .spec("DSH-08"),
    .timeLimit(.minutes(3)))
func pipelineDisclosure() async throws {
    let built = await builder { $0.setCategory("status") }
    let pipeline = try #require(built.pipelineText)
    let view = await sheet(built)
    #expect(hostedElement(AXID.Dashboard.Editor.editAsQuery, in: view) == nil)  // closed at first
    press(label: "Pipeline", in: view)
    await settle(view)
    press(AXID.Dashboard.Editor.editAsQuery, in: view)
    #expect(!built.draft.isBuilt)
    #expect(built.draft.query.contains("$group") && pipeline.contains("$group"))
}
