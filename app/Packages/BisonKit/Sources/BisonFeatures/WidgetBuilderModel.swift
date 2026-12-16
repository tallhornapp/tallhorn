import BSONCore
import BisonDomain
import Foundation
import Observation
import SuiteCore

/// What a widget shows, as the builder offers it (DSH-08): each maps to a widget kind and chart mark.
public enum WidgetType: String, CaseIterable, Hashable, Sendable {
    case bar, line, area, scatter, pie, heatmap, number, table, text

    public var kind: WidgetDraft.Kind {
        switch self {
        case .bar, .line, .area, .scatter, .pie, .heatmap: .chart
        case .number: .metric
        case .table: .table
        case .text: .text
        }
    }

    public var mark: ChartSpec.Mark? {
        switch self {
        case .bar: .bar
        case .line: .line
        case .area: .area
        case .scatter: .point
        case .pie: .pie
        case .heatmap: .heatmap
        case .number, .table, .text: nil
        }
    }

    public init(kind: WidgetDraft.Kind, mark: ChartSpec.Mark) {
        switch kind {
        case .metric: self = .number
        case .table: self = .table
        case .text: self = .text
        case .chart:
            self =
                switch mark {
                case .bar: .bar
                case .line: .line
                case .area: .area
                case .point: .scatter
                case .pie: .pie
                case .heatmap: .heatmap
                }
        }
    }

    /// Charts that group rows (a category and values), as opposed to raw rows or a single value.
    public var groups: Bool { self != .scatter && self != .number && self != .text && self != .table }
}

/// How the builder treats a field's values: what it can bin, measure and filter.
public enum FieldKind: Hashable, Sendable {
    case number, date, string, bool, objectId, array, document, other

    public init(_ field: FieldSchema?) {
        switch field?.dominantType {
        case .int32, .int64, .double, .decimal: self = .number
        case .date, .timestamp: self = .date
        case .string, .symbol: self = .string
        case .bool: self = .bool
        case .objectId: self = .objectId
        case .array: self = .array
        case .document: self = .document
        default: self = .other
        }
    }
}

/// The widget builder (DSH-08), like Atlas Charts' chart builder: pick a connection, database and collection from
/// menus; fields come from a sampled schema; choose what to show; put fields on the category, series and value
/// channels (with binning and aggregation); add filters; and watch a live preview. The same form edits typed
/// queries (the escape hatch) and text widgets.
@Observable
public final class WidgetBuilderModel: Identifiable {
    public let id = UUID()
    public var draft: WidgetDraft {
        didSet {
            if draft != oldValue { schedulePreview() }
            matchFilterIDs()
        }
    }
    public private(set) var connectionID: UUID?
    public private(set) var schema: Loadable<CollectionSchema> = .idle
    /// The latest preview; stays while the next one runs (`isPreviewing`), so the chart doesn't flash.
    public private(set) var preview: Loadable<DashboardModel.WidgetContent> = .idle
    public private(set) var isPreviewing = false
    public private(set) var previewDuration: Duration?
    public var fieldSearch = ""
    /// Whether the user chose the type (the builder then stops suggesting one).
    public private(set) var isTypeChosen: Bool
    /// One stable identity per filter card, so a card keeps its own typed text when another card is removed.
    public private(set) var filterIDs: [UUID]

    /// Documents sampled for the field list (and filter values).
    public static let sampleSize = 1_000
    /// How long the preview waits after the last change.
    public static let previewDelay = Duration.milliseconds(350)
    /// Values offered in a filter's checklist.
    public static let filterValueCount = 20

    private let workspace: WorkspaceModel
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private var previewTask: Task<Void, Never>?
    private var schemaTask: Task<Void, Never>?
    private var sampled: Sampled?
    /// The sheet closed: nothing more is sampled or previewed.
    private var isStopped = false
    /// Whether connecting is the user's doing: they opened the builder, or have since acted in its sheet. One the user
    /// didn't open (brought back by an agent's action, say) doesn't connect until they do, so it never asks about an
    /// SSH server's key on anyone else's behalf, nor again and again (CONN-16).
    private var connectsForUser: Bool

    /// What the field list was sampled from.
    private struct Sampled: Equatable {
        let connection: UUID
        let namespace: MongoNamespace
    }

    /// `resolve` maps the draft's connection alias to a local connection (the dashboard's bindings). `initiator` opened
    /// (or brought back) the builder: by default whoever is behind the current task.
    public init(
        draft: WidgetDraft, workspace: WorkspaceModel, resolve: (String) -> UUID?,
        initiator: ConnectInitiator = .current,
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.draft = draft
        self.workspace = workspace
        connectsForUser = initiator.mayAskUser
        self.clock = clock
        self.now = now
        isTypeChosen = !draft.isNew
        filterIDs = draft.chart.filters.map { _ in UUID() }
        if draft.connection.isEmpty {
            // A new widget starts on a connection, whose name becomes its alias.
            connectionID =
                workspace.connections.first(where: { $0.state == .connected })?.id ?? workspace.connections.first?.id
            if let connectionID, let node = workspace.node(connectionID) { self.draft.connection = node.profile.name }
        } else {
            // A widget keeps the alias in its (shared) file; it changes only when the user picks another connection.
            connectionID = resolve(draft.connection)
        }
    }

    /// Stops sampling and previewing when the sheet closes: nothing keeps running for a widget no one is editing. A
    /// question about an SSH server's key that only this sheet could show goes with it, declined.
    public func stop() {
        isStopped = true
        previewTask?.cancel()
        schemaTask?.cancel()
        workspace.withdrawHostKeyQuestions(on: .sheet(id))
    }

    // MARK: SSH host keys (CONN-16)

    /// The question about an SSH server's key that connecting from this builder asked: the builder's sheet shows it,
    /// since the main window can't show one over it.
    public var hostKeyPrompt: HostKeyPrompt? { workspace.hostKeyPrompt(on: .sheet(id)) }

    /// The user's answer to `prompt`.
    public func answerHostKey(_ prompt: HostKeyPrompt, trust: Bool) {
        workspace.answerHostKey(prompt.id, trust: trust)
    }

    // MARK: Source

    public var connections: [ConnectionNode] { workspace.connections }

    public var databases: [String] {
        guard let connectionID else { return [] }
        return workspace.node(connectionID)?.databases.map(\.info.name) ?? []
    }

    public var collections: [String] {
        guard let connectionID,
            let node = workspace.node(connectionID)?.databases.first(where: { $0.info.name == draft.database }),
            case .loaded(let collections) = node.collections
        else { return [] }
        return collections.map(\.name).filter { !$0.hasPrefix("system.") }
    }

    /// Connects (when the user opened the builder), lists databases and collections, samples the collection and runs a
    /// first preview.
    public func start() async {
        await loadLists()
        await sampleSchema()
        schedulePreview(immediately: true)
    }

    /// Picking another connection makes it the widget's (its name becomes the alias). Picking one for an alias that
    /// doesn't resolve on this Mac keeps the alias: saving binds it to the pick, as the widget's own menu does.
    public func chooseConnection(_ id: UUID) async {
        guard !isStopped, let node = workspace.node(id) else { return }
        connectsForUser = true
        if id != connectionID {
            if connectionID != nil || draft.connection.isEmpty { draft.connection = node.profile.name }
            connectionID = id
            // What the previous connection showed isn't this one's.
            preview = .idle
            previewDuration = nil
        }
        await loadLists()
        if !databases.contains(draft.database) { draft.database = "" }
        if !collections.contains(draft.collection) { draft.collection = "" }
        await sampleSchema()
        schedulePreview(immediately: true)
    }

    public func chooseDatabase(_ name: String) async {
        connectsForUser = true
        draft.database = name
        await loadLists()
        if !collections.contains(draft.collection) { draft.collection = collections.first ?? "" }
        await sampleSchema()
    }

    public func chooseCollection(_ name: String) async {
        connectsForUser = true
        draft.collection = name
        await loadLists()
        await sampleSchema()
    }

    private func loadLists() async {
        guard !isStopped, let connectionID else { return }
        // The user's, from this sheet: a question about a new SSH host key shows here. A builder the user didn't open
        // uses only what's already connected until they act in it.
        if connectsForUser { await workspace.connect(connectionID, initiator: .userInSheet(id)) }
        if !draft.database.isEmpty {
            await workspace.loadCollections(database: draft.database, connection: connectionID)
        }
    }

    /// Samples the chosen collection for the field list (DSH-08); fields keep working without it.
    public func sampleSchema() async {
        schemaTask?.cancel()
        guard !isStopped, let connectionID, !draft.database.isEmpty,
            !draft.collection.isEmpty, let client = workspace.client(for: connectionID)
        else {
            schema = .idle
            sampled = nil
            return
        }
        let namespace = MongoNamespace(database: draft.database, collection: draft.collection)
        // Appearing again (or choosing the same collection) doesn't sample again; the same names on another
        // connection do.
        if sampled == Sampled(connection: connectionID, namespace: namespace), case .loaded = schema { return }
        sampled = Sampled(connection: connectionID, namespace: namespace)
        schema = .loading(progress: nil)
        let task = Task {
            do {
                let sampled = try await SchemaInference.sample(namespace, using: client, size: Self.sampleSize)
                guard !Task.isCancelled else { return }
                schema = .loaded(sampled)
            } catch is CancellationError {
            } catch {
                schema = .failed(Problem.unexpected(error))
            }
        }
        schemaTask = task
        await task.value
    }

    // MARK: Fields

    /// Sampled fields matching the search, in schema order (`_id` first).
    public var fields: [FieldSchema] {
        let all = schema.value?.fields ?? []
        let words = fieldSearch.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return all }
        return all.filter { field in words.allSatisfy { field.path.localizedStandardContains($0) } }
    }

    public func field(_ path: String) -> FieldSchema? { schema.value?[path] }
    public func kind(of path: String) -> FieldKind { FieldKind(field(path)) }

    // MARK: Type

    public var type: WidgetType {
        get { WidgetType(kind: draft.kind, mark: draft.mark) }
        set {
            isTypeChosen = true
            apply(newValue)
        }
    }

    private func apply(_ type: WidgetType) {
        draft.kind = type.kind
        if let mark = type.mark { draft.mark = mark }
        if type == .pie, draft.chart.limit == nil {
            draft.chart.limit = 6
            draft.chart.showsOthers = true
        }
        // Only a scatter plot keeps empty axis slots; a table's columns are a list.
        if type != .scatter, draft.chart.fields.contains("") { draft.chart.fields.removeAll { $0.isEmpty } }
    }

    // MARK: Channels

    /// Puts `path` on the category channel (nil clears it), with defaults for its type: dates by month in date
    /// order, arrays one category per element. Suggests a line chart for dates while the user hasn't chosen a type.
    /// A table's Then By shows only under its Group By, so removing Group By moves Then By up rather than hiding it.
    public func setCategory(_ path: String?) {
        guard let path else {
            if type == .table, let series = draft.chart.series {
                draft.chart.dimension = series
                draft.chart.series = nil
            } else {
                draft.chart.dimension = nil
            }
            return
        }
        draft.chart.dimension = dimension(for: path)
        if kind(of: path) == .date {
            draft.chart.sort = .categoryAscending
            if !isTypeChosen, type == .bar { apply(.line) }
        }
    }

    public func setSeries(_ path: String?) {
        draft.chart.series = path.map(dimension(for:))
    }

    private func dimension(for path: String) -> ChartDimension {
        let field = field(path)
        let binning: ChartBinning = FieldKind(field) == .date ? .period(.month) : .none
        let array: ArrayReduction = field?.types.contains(where: { $0.type == .array }) == true ? .unwind : .none
        return ChartDimension(field: path, binning: binning, array: array)
    }

    public func updateCategory(_ change: (inout ChartDimension) -> Void) {
        guard var dimension = draft.chart.dimension else { return }
        change(&dimension)
        draft.chart.dimension = dimension
    }

    public func updateSeries(_ change: (inout ChartDimension) -> Void) {
        guard var dimension = draft.chart.series else { return }
        change(&dimension)
        draft.chart.series = dimension
    }

    /// Adds a value: the count (no field), a sum for numbers, or a distinct count for anything else.
    public func addMeasure(_ path: String? = nil) {
        let aggregate: ChartMeasure.Aggregate =
            switch path.map(kind(of:)) {
            case nil: .count
            case .number?: .sum
            default: .countDistinct
            }
        draft.chart.measures.append(ChartMeasure(field: path, aggregate: aggregate))
    }

    /// A field dropped on the value channel: another value where several fit, else the (only) value's field.
    public func addMeasureOrReplace(_ path: String, allowsMany: Bool) {
        if allowsMany || draft.chart.measures.isEmpty {
            addMeasure(path)
        } else {
            let aggregates = aggregates(for: path)
            updateMeasure(at: 0) { measure in
                measure.field = path
                if !aggregates.contains(measure.aggregate) || measure.aggregate == .count {
                    measure.aggregate = kind(of: path) == .number ? .sum : .countDistinct
                }
            }
        }
    }

    public func updateMeasure(at index: Int, _ change: (inout ChartMeasure) -> Void) {
        guard draft.chart.measures.indices.contains(index) else { return }
        change(&draft.chart.measures[index])
    }

    public func removeMeasure(at index: Int) {
        guard draft.chart.measures.indices.contains(index) else { return }
        draft.chart.measures.remove(at: index)
    }

    /// The aggregates that make sense for `path` (count needs no field; sums and means need numbers).
    public func aggregates(for path: String?) -> [ChartMeasure.Aggregate] {
        guard let path else { return [.count] }
        return kind(of: path) == .number ? ChartMeasure.Aggregate.allCases : [.count, .countDistinct, .min, .max]
    }

    /// The binnings a category on `path` can use.
    public func binnings(for path: String) -> [ChartBinning] {
        switch kind(of: path) {
        case .date: [.none] + DatePeriod.allCases.map(ChartBinning.period) + DateCycle.allCases.map(ChartBinning.cyclic)
        case .number: [.none] + [1, 5, 10, 100, 1_000].map(ChartBinning.number)
        default: [.none]
        }
    }

    /// Raw rows (tables without grouping, scatter plots): the field at `index`. A scatter plot's axes are fixed slots
    /// (x, y), so clearing x leaves y on the y axis; a table's columns are a list (appended past the end, closed up
    /// when one is removed).
    public func setRawField(_ path: String?, at index: Int) {
        guard index >= 0 else { return }
        var fields = draft.chart.fields
        if type == .scatter {
            while fields.count <= index { fields.append("") }
            fields[index] = path ?? ""
            while fields.last?.isEmpty == true { fields.removeLast() }
        } else if let path {
            if fields.indices.contains(index) { fields[index] = path } else { fields.append(path) }
        } else if fields.indices.contains(index) {
            fields.remove(at: index)
        }
        draft.chart.fields = fields
    }

    // MARK: Filters

    /// A filter card for `path`, ready for its type: values to tick for strings and booleans, a range for numbers,
    /// the last 30 days for dates, "exists" for anything else.
    public func addFilter(_ path: String) {
        let condition: ChartFilter.Condition =
            switch kind(of: path) {
            case .string, .objectId, .bool: .oneOf([])
            case .number: .between(min: nil, max: nil)
            case .date: .last(30, .day)
            default: .exists(true)
            }
        draft.chart.filters.append(ChartFilter(field: path, condition: condition))
    }

    public func updateFilter(at index: Int, _ condition: ChartFilter.Condition) {
        guard draft.chart.filters.indices.contains(index) else { return }
        draft.chart.filters[index].condition = condition
    }

    public func removeFilter(at index: Int) {
        guard draft.chart.filters.indices.contains(index) else { return }
        // The card's identity goes with it, so the cards after it keep theirs.
        filterIDs.remove(at: index)
        draft.chart.filters.remove(at: index)
    }

    /// The filter cards, each with its stable identity.
    public var filterCards: [FilterItem] {
        zip(filterIDs, draft.chart.filters).enumerated().map { FilterItem(id: $1.0, index: $0, filter: $1.1) }
    }

    public struct FilterItem: Identifiable, Equatable {
        public let id: UUID
        public let index: Int
        public let filter: ChartFilter
    }

    /// Filters added or removed without `addFilter`/`removeFilter` (a whole draft set at once) get identities too.
    private func matchFilterIDs() {
        let count = draft.chart.filters.count
        if filterIDs.count < count {
            filterIDs += (filterIDs.count..<count).map { _ in UUID() }
        } else if filterIDs.count > count {
            filterIDs.removeLast(filterIDs.count - count)
        }
    }

    /// Up to 20 sampled values of `path`, as the filter's literals (`'paid'`, `42`, `true`): the enum values when
    /// the sample says it's one, else the examples.
    public func filterValues(for path: String) -> [String] {
        guard let field = field(path) else { return kind(of: path) == .bool ? ["true", "false"] : [] }
        if FieldKind(field) == .bool { return ["true", "false"] }
        let values = field.enumValues ?? field.examples
        return values.prefix(Self.filterValueCount).map { ShellSyntax.render($0) }
    }

    // MARK: Preview

    /// The generated pipeline as shell text ("Show Pipeline").
    public var pipelineText: String? {
        guard draft.isBuilt, let pipeline = try? ChartPipeline.build(draft.builtChart, now: now(), limit: draft.limit)
        else { return nil }
        return ShellSyntax.render(
            .array(BSONDocument(array: pipeline.map(BSONValue.document))), style: .pretty(indent: 2))
    }

    /// A title like Atlas's: "Sum of total by status (month)".
    public var suggestedTitle: String {
        let chart = draft.builtChart
        if draft.kind == .text { return String(localized: "widgetBuilder.notes", defaultValue: "Notes") }
        if draft.kind == .chart, draft.mark == .point, chart.fields.count >= 2 {
            return String(localized: "widgetBuilder.by", defaultValue: "\(chart.fields[1]) by \(chart.fields[0])")
        }
        let value =
            chart.measures.first.map(Self.describe) ?? String(localized: "common.documents", defaultValue: "Documents")
        guard let category = chart.dimension else {
            return draft.kind == .table ? draft.collection : value
        }
        return String(localized: "widgetBuilder.by", defaultValue: "\(value) by \(ChartPipeline.label(category))")
    }

    private static func describe(_ measure: ChartMeasure) -> String {
        if let label = measure.label, !label.isEmpty { return label }
        let field = measure.field ?? ""
        return switch measure.aggregate {
        case .count: String(localized: "widgetBuilder.count", defaultValue: "Count")
        case .countDistinct: String(localized: "widgetBuilder.distinct", defaultValue: "Distinct \(field)")
        case .sum: String(localized: "widgetBuilder.sumOf", defaultValue: "Sum of \(field)")
        case .mean: String(localized: "widgetBuilder.average", defaultValue: "Average \(field)")
        case .min: String(localized: "widgetBuilder.min", defaultValue: "Min \(field)")
        case .max: String(localized: "widgetBuilder.max", defaultValue: "Max \(field)")
        }
    }

    /// The widget to save: the suggested title when none was typed.
    public var widget: DashboardWidget? {
        var draft = draft
        if draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.title = suggestedTitle }
        return draft.widget
    }

    /// Why it can't be saved yet (the title is suggested, so it's never the reason).
    public var problem: String? {
        var draft = draft
        if draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft.title = suggestedTitle }
        return draft.problem
    }

    /// Turns a built widget into a typed query (one way).
    public func convertToQuery() { draft.convertToQuery(now: now()) }

    /// Runs the preview after `previewDelay`, replacing a pending or running one.
    public func schedulePreview(immediately: Bool = false) {
        previewTask?.cancel()
        guard !isStopped else { return }
        guard draft.kind != .text else {
            preview = .idle
            return
        }
        let delay = immediately ? Duration.zero : Self.previewDelay
        previewTask = Task {
            if delay > .zero {
                do {
                    try await clock.sleep(for: delay)
                } catch {
                    return
                }
            }
            await runPreview()
        }
    }

    /// Waits for the pending preview (tests).
    public func previewSettled() async { await previewTask?.value }

    private func runPreview() async {
        var draft = draft
        draft.title = String(localized: "widgetBuilder.previewTitle", defaultValue: "Preview")
        guard let widget = draft.widget, let source = widget.source else {
            preview = .idle
            return
        }
        let statement: QueryStatement
        let collection: String
        switch DashboardModel.statement(for: source, now: now()) {
        case .success(let (built, name)):
            statement = built
            collection = name
        case .failure(let problem):
            preview = .failed(problem)
            return
        }
        // Nothing from another connection stays shown.
        guard let connectionID else {
            preview = .idle
            return
        }
        guard let client = workspace.client(for: connectionID) else {
            if case .failed(let problem)? = workspace.node(connectionID)?.state {
                preview = .failed(problem)
            } else {
                preview = .idle
            }
            return
        }
        isPreviewing = true
        defer { isPreviewing = false }
        let limit: Int = if case .metric = widget.kind { 1 } else { source.limit }
        let runner = QueryRunner(pageSize: limit, maxTimeMS: workspace.queryDefaults().maxTimeMS)
        let elapsed = clock.stopwatch()
        do {
            let result = try await runner.run(
                statement, in: MongoNamespace(database: source.database, collection: collection), client: client)
            try Task.checkCancellation()
            let content = await DashboardModel.content(result, kind: widget.kind, chart: source.chart)
            try Task.checkCancellation()
            preview = .loaded(content)
            previewDuration = elapsed()
        } catch is CancellationError {
        } catch let refusal as QueryRunner.Refusal {
            preview = .failed(
                Problem(
                    title: String(localized: "widgetBuilder.dashboardsOnlyRead", defaultValue: "Dashboards only read"),
                    message: refusal.message))
        } catch {
            preview = .failed(Problem.unexpected(error))
        }
    }
}
