import BSONCore
import BisonDomain
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Testing

@testable import BisonFeatures

private let sample = ConnectionProfile(name: "Sample", uri: "mongodb://sample")
private let other = ConnectionProfile(name: "Other", uri: "mongodb://other")
private let production = ConnectionProfile(name: "Prod", uri: "mongodb://prod", environment: .production)

/// A builder for a new widget on Sample ▸ qa_shop ▸ orders, started (lists, schema, first preview). `resolve` maps
/// aliases to connections (by default "Sample" only).
@MainActor
private func started(
    _ draft: WidgetDraft? = nil, clock: TestClock = TestClock(),
    connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(),
    resolve: [String: UUID] = ["Sample": sample.id]
) async -> WidgetBuilderModel {
    let workspace = WorkspaceModel(connections: [sample, other, production], connector: connector)
    var initial = draft ?? WidgetDraft()
    if draft == nil {
        initial.database = "qa_shop"
        initial.collection = "orders"
    }
    let builder = WidgetBuilderModel(
        draft: initial, workspace: workspace, resolve: { resolve[$0] }, clock: clock,
        now: { Date(timeIntervalSince1970: 1_767_225_600) })
    await builder.start()
    await builder.previewSettled()
    return builder
}

/// Lets the debounced preview run.
@MainActor
private func settle(_ builder: WidgetBuilderModel, _ clock: TestClock) async {
    await clock.waitForSleepers()
    clock.advance(by: WidgetBuilderModel.previewDelay)
    await builder.previewSettled()
}

@Test("the builder starts on the first connection, lists its data and samples the collection", .spec("DSH-08"))
func builderStarts() async throws {
    let builder = await started()
    #expect(builder.connectionID == sample.id && builder.draft.connection == "Sample")
    #expect(builder.connections.count == 3 && builder.databases.contains("qa_shop"))
    #expect(builder.collections.contains("orders") && !builder.collections.contains { $0.hasPrefix("system.") })
    #expect(builder.schema.value?.sampleSize == 240)
    #expect(builder.fields.first?.path == "_id")
    builder.fieldSearch = "stat"
    #expect(builder.fields.map(\.path) == ["status"])
    #expect(builder.kind(of: "status") == .string && builder.kind(of: "total") == .number)
    #expect(builder.kind(of: "createdAt") == .date && builder.kind(of: "items") == .array)
    #expect(builder.kind(of: "_id") == .objectId && builder.kind(of: "missing") == .other)
    #expect(builder.isTypeChosen == false && builder.type == .bar)
    // Nothing to show yet: the preview says what's missing.
    #expect(
        builder.preview == .failed(Problem(title: "The widget isn't complete", message: "")) || builder.preview == .idle
    )
}

@Test("choosing a connection, database and collection keeps the draft consistent and samples again", .spec("DSH-08"))
func builderChoosesSource() async throws {
    let builder = await started()
    await builder.chooseCollection("users")
    #expect(builder.draft.collection == "users" && builder.schema.value?["plan"] != nil)
    await builder.chooseCollection("users")  // the same collection isn't sampled again
    await builder.chooseDatabase("qa_shop")
    #expect(builder.draft.collection == "users")
    await builder.chooseConnection(other.id)
    #expect(builder.draft.connection == "Other" && builder.connectionID == other.id)
    await builder.chooseConnection(UUID())  // unknown: ignored
    #expect(builder.connectionID == other.id)
    await builder.chooseDatabase("nope")
    #expect(builder.draft.collection.isEmpty && builder.collections.isEmpty && builder.schema == .idle)
}

@Test("fields get defaults for their type on each channel, and dates suggest a line chart", .spec("DSH-08"))
func builderChannelDefaults() async throws {
    let builder = await started()
    builder.setCategory("createdAt")
    #expect(builder.draft.chart.dimension == ChartDimension(field: "createdAt", binning: .period(.month)))
    #expect(builder.draft.chart.sort == .categoryAscending && builder.type == .line)
    builder.setCategory("items")
    #expect(builder.draft.chart.dimension?.array == .unwind)
    builder.updateCategory { $0.array = .length }
    #expect(builder.draft.chart.dimension?.array == .length)
    builder.setCategory(nil)
    builder.updateCategory { $0.field = "ignored" }
    #expect(builder.draft.chart.dimension == nil)

    // Once the user picks a type, dates don't change it.
    builder.type = .bar
    builder.setCategory("createdAt")
    #expect(builder.type == .bar && builder.isTypeChosen)

    builder.setSeries("status")
    builder.updateSeries { $0.binning = .none }
    #expect(builder.draft.chart.series == ChartDimension(field: "status"))
    builder.setSeries(nil)
    builder.updateSeries { $0.field = "x" }
    #expect(builder.draft.chart.series == nil)

    #expect(builder.binnings(for: "createdAt").count == 1 + DatePeriod.allCases.count + DateCycle.allCases.count)
    #expect(builder.binnings(for: "total").count == 6)
    #expect(builder.binnings(for: "status") == [.none])
}

@Test("values default to a sum for numbers and a distinct count otherwise, and can be changed", .spec("DSH-08"))
func builderMeasures() async throws {
    let builder = await started()
    builder.addMeasure()
    builder.addMeasure("total")
    builder.addMeasure("userEmail")
    #expect(builder.draft.chart.measures.map(\.aggregate) == [.count, .sum, .countDistinct])
    #expect(builder.aggregates(for: nil) == [.count])
    #expect(builder.aggregates(for: "total") == ChartMeasure.Aggregate.allCases)
    #expect(builder.aggregates(for: "status") == [.count, .countDistinct, .min, .max])
    builder.updateMeasure(at: 1) { $0.aggregate = .max }
    builder.updateMeasure(at: 9) { $0.aggregate = .min }
    builder.removeMeasure(at: 0)
    builder.removeMeasure(at: 9)
    #expect(builder.draft.chart.measures.map(\.aggregate) == [.max, .countDistinct])

    // Dropping on a single-value channel replaces the field, with an aggregate that fits it.
    let single = await started()
    single.addMeasureOrReplace("total", allowsMany: false)
    #expect(single.draft.chart.measures == [ChartMeasure(field: "total", aggregate: .sum)])
    single.addMeasureOrReplace("status", allowsMany: false)
    #expect(single.draft.chart.measures == [ChartMeasure(field: "status", aggregate: .countDistinct)])
    single.updateMeasure(at: 0) { $0.aggregate = .max }
    single.addMeasureOrReplace("userEmail", allowsMany: false)
    #expect(single.draft.chart.measures == [ChartMeasure(field: "userEmail", aggregate: .max)])
    single.addMeasureOrReplace("total", allowsMany: true)
    #expect(single.draft.chart.measures.count == 2)

    // Raw fields for scatter plots and plain tables.
    single.setRawField("total", at: 0)
    single.setRawField("createdAt", at: 5)
    single.setRawField("status", at: 1)
    #expect(single.draft.chart.fields == ["total", "status"])
    single.setRawField(nil, at: 0)
    single.setRawField(nil, at: 7)
    #expect(single.draft.chart.fields == ["status"])
}

@Test("filters start ready for their field's type and offer sampled values", .spec("DSH-08"))
func builderFilters() async throws {
    let builder = await started()
    for path in ["status", "total", "createdAt", "items", "_id"] { builder.addFilter(path) }
    #expect(
        builder.draft.chart.filters.map(\.condition) == [
            .oneOf([]), .between(min: nil, max: nil), .last(30, .day), .exists(true), .oneOf([]),
        ])
    #expect(
        builder.filterValues(for: "status") == ["\"new\"", "\"paid\"", "\"shipped\"", "\"failed\"", "\"refunded\""])
    #expect(builder.filterValues(for: "total").count <= WidgetBuilderModel.filterValueCount)
    #expect(builder.filterValues(for: "missing").isEmpty)
    builder.updateFilter(at: 0, .oneOf(["\"paid\""]))
    builder.updateFilter(at: 99, .exists(false))
    builder.removeFilter(at: 1)
    builder.removeFilter(at: 99)
    #expect(builder.draft.chart.filters.first?.condition == .oneOf(["\"paid\""]))
    #expect(builder.draft.chart.filters.count == 4)

    let users = await started()
    await users.chooseCollection("users")
    users.addFilter("plan")
    #expect(users.filterValues(for: "plan").count == 4)
}

@Test("the builder suggests a title, shows its pipeline and can turn into a query", .spec("DSH-08"))
func builderTitlesAndPipeline() async throws {
    let builder = await started()
    #expect(builder.suggestedTitle == "Count")
    #expect(builder.problem == "Choose the field for the x axis.")
    builder.setCategory("status")
    #expect(builder.suggestedTitle == "Count by status")
    #expect(builder.problem == nil && builder.widget?.title == "Count by status")
    builder.draft.title = "Mine"
    #expect(builder.widget?.title == "Mine")
    for (aggregate, text) in [
        (ChartMeasure.Aggregate.countDistinct, "Distinct total"), (.sum, "Sum of total"), (.mean, "Average total"),
        (.min, "Min total"), (.max, "Max total"),
    ] {
        builder.draft.chart.measures = [ChartMeasure(field: "total", aggregate: aggregate)]
        #expect(builder.suggestedTitle == "\(text) by status")
    }
    builder.draft.chart.measures = [ChartMeasure(field: "total", aggregate: .sum, label: "Revenue")]
    #expect(builder.suggestedTitle == "Revenue by status")
    #expect(builder.pipelineText?.contains("$group") == true)

    builder.type = .number
    #expect(builder.suggestedTitle == "Revenue")
    builder.type = .table
    builder.draft.chart = ChartQuery()
    #expect(builder.suggestedTitle == "orders")
    builder.type = .scatter
    builder.draft.chart.fields = ["total", "createdAt"]
    #expect(builder.suggestedTitle == "createdAt by total")
    builder.type = .pie
    #expect(builder.draft.chart.limit == 6 && builder.draft.chart.showsOthers)
    builder.type = .text
    #expect(builder.suggestedTitle == "Notes")

    builder.type = .bar
    builder.setCategory("status")
    builder.convertToQuery()
    #expect(!builder.draft.isBuilt && builder.draft.query.contains("aggregate"))
    #expect(builder.pipelineText == nil)
    #expect(builder.draft.x == "status" && builder.draft.y == "count")
}

@Test("the preview runs after a pause, keeps the last result and says what's wrong", .spec("DSH-08"))
func builderPreview() async throws {
    let clock = TestClock()
    let connector = ScriptedDatabaseConnector()
    let builder = await started(clock: clock, connector: connector)
    builder.setCategory("status")
    await settle(builder, clock)
    guard case .loaded(.chart(let chart)) = builder.preview else {
        Issue.record("expected a chart, got \(builder.preview)")
        return
    }
    #expect(chart.points.count == 5 && builder.previewDuration != nil && !builder.isPreviewing)

    // Server-side JavaScript is refused before anything runs.
    builder.addFilter("status")
    builder.draft.chart.filters[0] = ChartFilter(field: "$where", condition: .exists(true))
    await settle(builder, clock)
    guard case .failed = builder.preview else {
        Issue.record("expected a refusal, got \(builder.preview)")
        return
    }
    builder.draft.chart.filters = []

    // Query failures show on the preview.
    connector.failAggregate(with: Problem(title: "Boom", message: "no"))
    builder.type = .table
    await settle(builder, clock)
    #expect(builder.preview == .failed(Problem(title: "Boom", message: "no")))

    // Text widgets have nothing to run; incomplete ones say why.
    builder.type = .text
    #expect(builder.preview == .idle)
    builder.type = .heatmap
    await settle(builder, clock)
    #expect(builder.preview == .idle)
}

@Test("editing a typed widget opens in query mode and keeps its source", .spec("DSH-08"))
func builderEditsTypedWidgets() async throws {
    let typed = DashboardWidget(
        title: "Typed", kind: .table(TableSpec()),
        source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find().limit(3)"))
    let builder = await started(WidgetDraft(editing: typed))
    #expect(!builder.draft.isBuilt && builder.isTypeChosen && builder.pipelineText == nil)
    guard case .loaded(.rows(let rows, _)) = builder.preview else {
        Issue.record("expected rows, got \(builder.preview)")
        return
    }
    #expect(rows.count == 3)
    // An alias that doesn't resolve leaves the connection to choose.
    let lost = DashboardWidget(
        title: "Lost", kind: .table(TableSpec()),
        source: DataSource(connection: "gone", database: "qa_shop", query: "db.orders.find()"))
    let orphan = await started(WidgetDraft(editing: lost))
    #expect(orphan.connectionID == nil && orphan.databases.isEmpty && orphan.collections.isEmpty)
    #expect(orphan.preview == .idle)
}
// MARK: - Shared aliases (DSH-02)

@Test("editing a widget keeps its shared connection alias until the user picks another connection", .spec("DSH-02"))
func builderKeepsTheAlias() async throws {
    let widget = DashboardWidget(
        id: "w", title: "Orders", kind: .table(TableSpec()),
        source: DataSource(connection: "prod (read-only)", database: "qa_shop", query: "db.orders.find().limit(3)"))
    let builder = await started(WidgetDraft(editing: widget), resolve: ["prod (read-only)": sample.id])
    #expect(builder.connectionID == sample.id && builder.draft.connection == "prod (read-only)")
    builder.draft.title = "Latest orders"
    #expect(builder.widget?.source?.connection == "prod (read-only)")
    // Picking the connection it already uses keeps the alias; picking another one names that one.
    await builder.chooseConnection(sample.id)
    #expect(builder.draft.connection == "prod (read-only)")
    await builder.chooseConnection(other.id)
    #expect(builder.connectionID == other.id && builder.draft.connection == "Other")

    // An alias that doesn't resolve on this Mac stays: the pick says which connection it means here.
    let lost = DashboardWidget(
        id: "l", title: "Lost", kind: .table(TableSpec()),
        source: DataSource(connection: "teammate-db", database: "qa_shop", query: "db.orders.find()"))
    let orphan = await started(WidgetDraft(editing: lost))
    #expect(orphan.connectionID == nil)
    await orphan.chooseConnection(sample.id)
    #expect(orphan.connectionID == sample.id && orphan.draft.connection == "teammate-db")
}

// MARK: - Production and closing (DSH-05)

@Test("the builder samples and previews on a production connection right away", .spec("DSH-05", "DSH-08"))
func builderRunsOnProduction() async throws {
    let connector = ScriptedDatabaseConnector()
    var draft = WidgetDraft()
    draft.connection = "Prod"
    draft.database = "qa_shop"
    draft.collection = "orders"
    draft.chart.dimension = ChartDimension(field: "status")
    let builder = await started(draft, connector: connector, resolve: ["Prod": production.id])
    #expect(connector.calls.samples.count == 1 && builder.schema.value != nil)
    guard case .loaded(.chart(let chart)) = builder.preview else {
        Issue.record("expected a chart, got \(builder.preview)")
        return
    }
    #expect(chart.points.count == 5)
}

@Test("closing the builder stops its preview and sampling", .spec("DSH-08"))
func builderStopsWhenClosed() async throws {
    let clock = TestClock()
    let connector = ScriptedDatabaseConnector()
    let builder = await started(clock: clock, connector: connector)
    let samples = connector.calls.samples.count
    builder.setCategory("status")  // a preview is now waiting for its delay
    builder.stop()
    clock.advance(by: WidgetBuilderModel.previewDelay)
    await builder.previewSettled()
    builder.schedulePreview(immediately: true)
    await builder.previewSettled()
    await builder.chooseCollection("users")
    await builder.chooseConnection(other.id)
    #expect(connector.calls.aggregates.isEmpty && connector.calls.samples.count == samples)
    #expect(builder.connectionID == sample.id)
}

@Test("a preview never shows another connection's data, and says why its own connection can't run it", .spec("DSH-08"))
func builderPreviewFollowsTheConnection() async throws {
    let clock = TestClock()
    let connector = ScriptedDatabaseConnector()
    let builder = await started(clock: clock, connector: connector)
    builder.setCategory("status")
    await clock.waitForSleepers()
    clock.advance(by: WidgetBuilderModel.previewDelay)
    await builder.previewSettled()
    guard case .loaded = builder.preview else {
        Issue.record("expected Sample's preview, got \(builder.preview)")
        return
    }
    let down = Problem(title: "Can't reach other", message: "down")
    connector.failConnect(with: down)
    await builder.chooseConnection(other.id)
    await builder.previewSettled()
    #expect(builder.preview == .idle && builder.previewDuration == nil)

    // A widget on a connection that can't connect says so.
    var draft = WidgetDraft()
    draft.connection = "Other"
    draft.database = "qa_shop"
    draft.collection = "orders"
    draft.chart.dimension = ChartDimension(field: "status")
    let offline = await started(draft, connector: connector, resolve: ["Other": other.id])
    #expect(offline.preview == .failed(down))
}

// MARK: - Build ↔ Query (DSH-08)

@Test("switching Build to Query never replaces a query the user typed", .spec("DSH-08"))
func draftKeepsTypedQuery() throws {
    var draft = WidgetDraft()
    draft.title = "Orders"
    draft.connection = "Sample"
    draft.database = "qa_shop"
    draft.collection = "orders"
    draft.chart.dimension = ChartDimension(field: "status")
    draft.convertToQuery()
    let generated = draft.query
    #expect(!draft.isBuilt && generated.contains("aggregate") && draft.x == "status")

    // Untouched, the generated query follows the build.
    draft.isBuilt = true
    draft.chart.dimension = ChartDimension(field: "userEmail")
    draft.convertToQuery()
    #expect(draft.query.contains("userEmail") && draft.x == "userEmail")

    // Typed, it stays as typed, with the settings that name its rows.
    draft.query = "db.orders.find({ status: 'paid' })"
    draft.x = "status"
    draft.isBuilt = true
    draft.chart.dimension = ChartDimension(field: "total")
    draft.convertToQuery()
    #expect(!draft.isBuilt && draft.query == "db.orders.find({ status: 'paid' })" && draft.x == "status")

    // A typed widget, switched to Build and back.
    let typed = DashboardWidget(
        title: "Typed", kind: .table(TableSpec()),
        source: DataSource(connection: "Sample", database: "qa_shop", query: "db.orders.find().limit(3)"))
    var editing = WidgetDraft(editing: typed)
    editing.isBuilt = true
    editing.convertToQuery()
    #expect(editing.query == "db.orders.find().limit(3)")

    // A built widget from an older file carries its generated text: that follows the build.
    let built = DashboardWidget(
        title: "Built", kind: .table(TableSpec()),
        source: DataSource(
            connection: "Sample", database: "qa_shop", collection: "orders", query: "db.orders.aggregate([])",
            chart: ChartQuery(dimension: ChartDimension(field: "status"))))
    var old = WidgetDraft(editing: built)
    old.convertToQuery()
    #expect(old.query.contains("status"))
}

// MARK: - Channels (DSH-08)

@Test("a scatter plot's axes are fixed slots: removing x leaves y on y", .spec("DSH-08"))
func builderScatterSlots() async throws {
    let builder = await started()
    builder.type = .scatter
    builder.setRawField("createdAt", at: 1)
    #expect(builder.draft.chart.fields == ["", "createdAt"])
    builder.setRawField("total", at: 0)
    #expect(builder.widget?.source?.chart?.fields == ["total", "createdAt"])
    builder.setRawField(nil, at: 0)
    #expect(builder.draft.chart.fields == ["", "createdAt"])
    #expect(builder.problem == "Choose the fields for the x and y axes.")
    builder.setRawField(nil, at: 1)
    builder.setRawField(nil, at: -1)
    #expect(builder.draft.chart.fields.isEmpty)
    // Leaving the scatter plot closes the gaps.
    builder.setRawField("createdAt", at: 1)
    builder.type = .table
    #expect(builder.draft.chart.fields == ["createdAt"])
}

@Test("removing a table's Group By moves its Then By up instead of hiding it", .spec("DSH-08"))
func builderTableThenBy() async throws {
    let builder = await started()
    builder.type = .table
    builder.setCategory("status")
    builder.setSeries("userEmail")
    builder.setCategory(nil)
    #expect(builder.draft.chart.dimension?.field == "userEmail" && builder.draft.chart.series == nil)
    builder.setCategory(nil)
    #expect(builder.draft.chart.dimension == nil)
    // A chart's Series well stays visible without an x axis, so it stays.
    builder.type = .bar
    builder.setCategory("status")
    builder.setSeries("userEmail")
    builder.setCategory(nil)
    #expect(builder.draft.chart.dimension == nil && builder.draft.chart.series?.field == "userEmail")
}

@Test("filter cards keep their identity when another card is removed", .spec("DSH-08"))
func builderFilterIdentity() async throws {
    let builder = await started()
    for path in ["status", "total", "createdAt"] { builder.addFilter(path) }
    let ids = builder.filterCards.map(\.id)
    #expect(Set(ids).count == 3 && builder.filterCards.map(\.filter.field) == ["status", "total", "createdAt"])
    builder.removeFilter(at: 0)
    #expect(builder.filterCards.map(\.id) == Array(ids.dropFirst()))
    #expect(builder.filterCards.map(\.index) == [0, 1])
    // Filters set all at once get identities too.
    builder.draft.chart.filters = []
    #expect(builder.filterCards.isEmpty)
    builder.draft.chart.filters = [ChartFilter(field: "a", condition: .exists(true))]
    #expect(builder.filterCards.count == 1)
}

// MARK: - Untrusted builds (DSH-05)

@Test("a widget whose build holds out-of-range values opens in the builder without crashing", .spec("DSH-05", "DSH-08"))
func builderOpensOutOfRangeBuild() async throws {
    let chart = ChartQuery(
        filters: [ChartFilter(field: "createdAt", condition: .last(.max, .quarter))],
        dimension: ChartDimension(field: "items", binning: .number(1e19), array: .element(3_000_000_000)))
    let widget = DashboardWidget(
        id: "h", title: "", kind: .chart(ChartSpec(mark: .bar, x: "")),
        source: DataSource(connection: "Sample", database: "qa_shop", collection: "orders", query: "", chart: chart))
    let builder = await started(WidgetDraft(editing: widget))
    #expect(builder.pipelineText != nil && builder.problem == nil)
    #expect(builder.suggestedTitle.contains("bins of"))
    if case .failed(let problem) = builder.preview { Issue.record("preview failed: \(problem)") }
}
