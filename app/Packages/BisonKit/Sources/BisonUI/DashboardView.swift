import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import Charts
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI

/// The detail pane for a selected dashboard: the dashboard, or why it can't be shown.
struct DashboardDetail: View {
    let dashboards: DashboardsModel
    let workspace: WorkspaceModel

    var body: some View {
        if let current = dashboards.current {
            DashboardView(model: current, workspace: workspace).id(current.id)
        } else if let problem = dashboards.openProblem {
            ContentUnavailableView {
                Label(problem.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text(problem.message)
            } actions: {
                // Reloading opens the selected dashboard again.
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                    Task { await dashboards.reload() }
                }
            }
            .accessibilityContainer(AXID.Dashboard.problem, label: problem.title)
        } else {
            DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A dashboard (DSH-03…DSH-06): a bar with refresh and edit controls over a grid of widget cards.
struct DashboardView: View {
    @Bindable var model: DashboardModel
    let workspace: WorkspaceModel
    @State private var title = ""
    @Environment(\.undoManager) private var undoManager
    @Environment(AgentsHost.self) private var agents: AgentsHost?

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let problem = model.problem {
                ProblemBanner(problem: problem) { model.dismissProblem() }
            }
            if model.dashboard.widgets.isEmpty {
                empty
            } else {
                ScrollView { DashboardGrid(model: model, workspace: workspace).padding(Spacing.l) }
            }
        }
        .onAppear {
            // The window's, normally given when the dashboard opened (`DashboardsModel.undoManager`).
            if model.undoManager == nil { model.undoManager = undoManager }
            title = model.dashboard.title
        }
        .onChange(of: model.dashboard.title) { title = model.dashboard.title }
        .onChange(of: model.isEditing) { if !model.isEditing { model.setTitle(title) } }
        .task(id: model.dashboard.refresh) { await model.autoRefresh() }
        .sheet(item: $model.builder) { builder in
            WidgetBuilderSheet(
                builder: builder, save: { Task { await model.commitDraft() } }, cancel: { model.cancelDraft() })
        }
        .accessibilityContainer(AXID.Dashboard.view, label: model.dashboard.title)
    }

    private var bar: some View {
        HStack(spacing: Spacing.s) {
            // The dashboard's name lives here (the window title says "Dashboards"); editing makes it a field.
            if model.isEditing {
                TextField(String(localized: "dashboard.title", defaultValue: "Title"), text: $title)
                    .textFieldStyle(.roundedBorder)
                    .font(.headline)
                    .frame(maxWidth: 320)
                    .onSubmit { model.setTitle(title) }
                    .accessibilityIdentifier(AXID.Dashboard.title)
            } else {
                Text(model.dashboard.title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(model.dashboard.title)
                    .accessibilityIdentifier(AXID.Dashboard.title)
            }
            Spacer(minLength: Spacing.s)
            if let refreshed = model.lastRefreshed {
                Text(
                    String(
                        localized: "dashboard.updated",
                        defaultValue: "Updated \(refreshed.formatted(date: .omitted, time: .shortened))")
                )
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier(AXID.Dashboard.updated)
            }
            Picker(
                String(localized: "common.refresh", defaultValue: "Refresh"),
                selection: Binding(get: { model.dashboard.refresh }, set: { model.setRefresh($0) })
            ) {
                ForEach(Dashboard.Refresh.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help(
                String(
                    localized: "dashboard.howOftenTheDashboard",
                    defaultValue: "How often the dashboard re-runs its widgets while it's open")
            )
            .accessibilityIdentifier(AXID.Dashboard.refreshInterval)
            if model.isEditing {
                Button(String(localized: "dashboard.addWidget", defaultValue: "Add Widget"), systemImage: "plus") {
                    model.beginAddingWidget()
                }
                .help(
                    String(
                        localized: "dashboard.addAChartTable", defaultValue: "Add a chart, table, number or note (⌥⌘A)")
                )
                .accessibilityIdentifier(AXID.Dashboard.addWidget)
            }
            if model.isRunning {
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), systemImage: "stop.fill") {
                    model.cancel()
                }
                .keyboardShortcut(".", modifiers: .command)
                .help(
                    String(localized: "dashboard.stopRunningTheWidgets", defaultValue: "Stop running the widgets (⌘.)")
                )
                .accessibilityIdentifier(AXID.Dashboard.cancel)
            } else {
                Button(String(localized: "common.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise") {
                    model.run()
                }
                .help(String(localized: "dashboard.runEveryWidgetAgain", defaultValue: "Run every widget again (⌘R)"))
                .accessibilityIdentifier(AXID.Dashboard.refresh)
            }
            Divider().frame(height: 16)
            if model.isEditing {
                Button(String(localized: "common.done", defaultValue: "Done")) { model.isEditing = false }
                    .prominentActionStyle()
                    .help(String(localized: "dashboard.finishEditingE", defaultValue: "Finish editing (⌥⌘E)"))
                    .accessibilityIdentifier(AXID.Dashboard.edit)
            } else {
                Button(String(localized: "dashboard.edit", defaultValue: "Edit")) { model.isEditing = true }
                    .help(
                        String(
                            localized: "dashboard.addChangeAndArrange",
                            defaultValue: "Add, change and arrange widgets (⌥⌘E)")
                    )
                    .accessibilityIdentifier(AXID.Dashboard.edit)
            }
            if let agents {
                Divider().frame(height: 16)
                AgentsStatusButton(agents: agents)
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, Spacing.m)
        .frame(height: QueryBuilderView.barHeight)
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(
                String(localized: "dashboard.noWidgets", defaultValue: "No Widgets"), systemImage: "rectangle.3.group")
        } description: {
            Text(
                String(
                    localized: "dashboard.addAChartTableNumber",
                    defaultValue: "Add a chart, table, number or note. Each widget runs one read-only query."))
        } actions: {
            Button(String(localized: "dashboard.addWidget", defaultValue: "Add Widget")) { model.beginAddingWidget() }
                .prominentActionStyle()
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityContainer(
            AXID.Dashboard.empty, label: String(localized: "dashboard.noWidgets", defaultValue: "No Widgets"))
    }
}

extension Dashboard.Refresh {
    var title: String {
        switch self {
        case .off: String(localized: "dashboard.refreshManually", defaultValue: "Refresh Manually")
        case .oneMinute: String(localized: "dashboard.everyMinute", defaultValue: "Every Minute")
        case .fiveMinutes: String(localized: "dashboard.every5Minutes", defaultValue: "Every 5 Minutes")
        case .fifteenMinutes: String(localized: "dashboard.every15Minutes", defaultValue: "Every 15 Minutes")
        }
    }
}

extension DashboardWidget.Height {
    /// Card heights, in points. Nonisolated: the grid `Layout` reads them.
    nonisolated var points: CGFloat {
        switch self {
        case .small: 150
        case .medium: 260
        case .large: 380
        }
    }

    var title: String {
        switch self {
        case .small: String(localized: "dashboard.small", defaultValue: "Small")
        case .medium: String(localized: "dashboard.medium", defaultValue: "Medium")
        case .large: String(localized: "dashboard.large", defaultValue: "Large")
        }
    }
}

// MARK: - Grid

/// Widgets in rows of four columns (DSH-03); widths are whole columns.
private struct DashboardGrid: View {
    let model: DashboardModel
    let workspace: WorkspaceModel

    var body: some View {
        DashboardGridLayout(widgets: model.dashboard.widgets, spacing: Spacing.m) {
            ForEach(model.dashboard.widgets) { widget in
                WidgetCard(model: model, workspace: workspace, widget: widget)
            }
        }
    }
}

/// Places one subview per widget (in the same order) in rows packed by `DashboardLayout`. A `Layout` sizes from the
/// width it's offered, so nothing is measured and fed back (which loops inside a scroll view).
struct DashboardGridLayout: Layout {
    let widgets: [DashboardWidget]
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = DashboardLayout.rows(widgets)
        let heights = rows.map { $0.map(\.height.points).max() ?? 0 }
        let height = heights.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.replacingUnspecifiedDimensions().width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = CGFloat(DashboardWidget.columns)
        let column = max(bounds.width - spacing * (columns - 1), 0) / columns
        var y = bounds.minY
        var index = 0
        for row in DashboardLayout.rows(widgets) {
            var x = bounds.minX
            for widget in row where index < subviews.count {
                let span = CGFloat(widget.width)
                let width = column * span + spacing * (span - 1)
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: widget.height.points))
                x += width + spacing
                index += 1
            }
            y += (row.map(\.height.points).max() ?? 0) + spacing
        }
    }
}

/// One widget: its title (and edit controls in edit mode) over its content or state.
private struct WidgetCard: View {
    let model: DashboardModel
    let workspace: WorkspaceModel
    let widget: DashboardWidget

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.xs) {
                Text(widget.title)
                    .font(.headline)
                    .lineLimit(1)
                    .help(widget.title)
                Spacer(minLength: Spacing.xs)
                if model.isEditing { editControls }
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(Spacing.m)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Color(nsColor: .separatorColor)))
        .contextMenu { menu }
        .accessibilityContainer(AXID.Dashboard.widget(widget.id), label: widget.title)
    }

    private var editControls: some View {
        HStack(spacing: Spacing.xxs) {
            Button(
                String(localized: "dashboard.moveEarlier", defaultValue: "Move Earlier"), systemImage: "chevron.left"
            ) { model.move(widget.id, by: -1) }
            .disabled(model.dashboard.widgets.first?.id == widget.id)
            .help(String(localized: "dashboard.moveEarlier", defaultValue: "Move Earlier"))
            .accessibilityIdentifier(AXID.Dashboard.widgetMove(widget.id, "earlier"))
            Button(String(localized: "dashboard.moveLater", defaultValue: "Move Later"), systemImage: "chevron.right") {
                model.move(widget.id, by: 1)
            }
            .disabled(model.dashboard.widgets.last?.id == widget.id)
            .help(String(localized: "dashboard.moveLater", defaultValue: "Move Later"))
            .accessibilityIdentifier(AXID.Dashboard.widgetMove(widget.id, "later"))
            Button(
                String(localized: "dashboard.editWidgetEllipsis", defaultValue: "Edit Widget…"), systemImage: "pencil"
            ) {
                model.beginEditing(widget.id)
            }
            .help(String(localized: "dashboard.editWidgetEllipsis", defaultValue: "Edit Widget…"))
            .accessibilityIdentifier(AXID.Dashboard.widgetEdit(widget.id))
            Button(String(localized: "dashboard.removeWidget", defaultValue: "Remove Widget"), systemImage: "trash") {
                model.remove(widget.id)
            }
            .help(String(localized: "dashboard.removeWidgetUndoWith", defaultValue: "Remove Widget (Undo with ⌘Z)"))
            .accessibilityIdentifier(AXID.Dashboard.widgetRemove(widget.id))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    @ViewBuilder private var menu: some View {
        Button(String(localized: "dashboard.editWidgetEllipsis", defaultValue: "Edit Widget…")) {
            model.beginEditing(widget.id)
        }
        if widget.runsQuery {
            Button(String(localized: "dashboard.refreshWidget", defaultValue: "Refresh Widget")) {
                model.run([widget.id])
            }
        }
        Divider()
        Button(String(localized: "dashboard.moveEarlier", defaultValue: "Move Earlier")) {
            model.move(widget.id, by: -1)
        }
        Button(String(localized: "dashboard.moveLater", defaultValue: "Move Later")) { model.move(widget.id, by: 1) }
        Divider()
        Button(String(localized: "dashboard.removeWidget", defaultValue: "Remove Widget"), role: .destructive) {
            model.remove(widget.id)
        }
    }

    @ViewBuilder private var content: some View {
        if case .text(let markdown) = widget.kind {
            ScrollView { Text(DashboardMarkdown.render(markdown)).frame(maxWidth: .infinity, alignment: .leading) }
        } else {
            switch model.state(of: widget) {
            case .idle:
                Text(String(localized: "common.notRunYet", defaultValue: "Not run yet")).foregroundStyle(.secondary)
            case .cancelled:
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(String(localized: "dashboard.widgetCancelled", defaultValue: "Cancelled"))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "dashboard.runWidget", defaultValue: "Run")) { model.run([widget.id]) }
                        .controlSize(.small)
                        .accessibilityIdentifier(AXID.Dashboard.retry(widget.id))
                }
            case .refused(let problem):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout.weight(.semibold))
                    Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                    // Running it again would be refused again: what helps is changing it.
                    Button(String(localized: "dashboard.editWidgetEllipsis", defaultValue: "Edit Widget…")) {
                        model.beginEditing(widget.id)
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier(AXID.Dashboard.fixWidget(widget.id))
                }
            case .loading:
                DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout.weight(.semibold))
                    Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                    Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) { model.run([widget.id]) }
                        .controlSize(.small)
                        .accessibilityIdentifier(AXID.Dashboard.retry(widget.id))
                }
            case .needsConnection(let alias):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(
                        String(
                            localized: "dashboard.whichConnectionIsOn",
                            defaultValue: "Which connection is “\(alias)” on this Mac?")
                    )
                    .font(.callout)
                    Menu(String(localized: "dashboard.chooseConnection", defaultValue: "Choose Connection")) {
                        ForEach(workspace.connections) { node in
                            Button(node.profile.name) { Task { await model.bind(alias, to: node.id) } }
                        }
                    }
                    .fixedSize()
                    .controlSize(.small)
                    .accessibilityIdentifier(AXID.Dashboard.bind(widget.id))
                }
            case .loaded(let content):
                WidgetContentView(content: content, widget: widget)
            }
        }
    }
}

/// Notes in text widgets: inline markdown with links removed, because dashboards are shared files and their text
/// is untrusted.
enum DashboardMarkdown {
    static func render(_ source: String) -> AttributedString {
        var text =
            (try? AttributedString(
                markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
        for run in text.runs where run.link != nil { text[run.range].link = nil }
        return text
    }
}

/// A widget's loaded result.
struct WidgetContentView: View {
    let content: DashboardModel.WidgetContent
    let widget: DashboardWidget

    var body: some View {
        switch content {
        case .metric(let value):
            if let value {
                Self.metricText(value)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .selectableUnderItsMenu()
                    // In the middle of the card, whatever its size.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Read as the widget and its number (QA F-M12-6: an unnamed "100.000").
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.metricLabel(widget.title, value))
            } else {
                Text(String(localized: "dashboard.noValue", defaultValue: "No value")).foregroundStyle(.secondary)
            }
        case .chart(let data):
            if data.points.isEmpty {
                Text(String(localized: "dashboard.noDataToPlot", defaultValue: "No data to plot")).foregroundStyle(
                    .secondary)
            } else if case .chart(let spec) = widget.kind {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    DashboardChart(data: data, mark: spec.mark)
                    if data.truncated || data.skipped > 0 { chartNote(data) }
                }
            }
        case .rows(let rows, let truncated):
            WidgetTable(rows: rows, truncated: truncated)
        }
    }

    /// The number with its unit as part of it: a symbol (%) smaller and raised to the digits' top, a word ("orders")
    /// smaller on the baseline. One `Text`, so a long number shrinks with its unit.
    static func metricText(_ value: MetricValue) -> Text {
        let number = Text(verbatim: value.text).font(Typography.metric)
        guard let unit = value.unit?.trimmingCharacters(in: .whitespaces), !unit.isEmpty else { return number }
        if unitIsSymbol(unit) {
            return number
                + Text(verbatim: unit).font(Typography.metricSymbol).baselineOffset(Typography.metricSymbolRaise)
        }
        return number + Text(verbatim: " " + unit).font(Typography.metricWord).foregroundStyle(.secondary)
    }

    /// A short unit without letters (%, ‰, °, $) reads as part of the number.
    static func unitIsSymbol(_ unit: String) -> Bool {
        unit.count <= 2 && !unit.contains(where: \.isLetter)
    }

    /// "Revenue: 100,000 USD".
    static func metricLabel(_ title: String, _ value: MetricValue) -> String {
        let number = [value.text, value.unit].compactMap { $0 }.joined(separator: " ")
        return String(localized: "dashboard.markLabel", defaultValue: "\(title): \(number)")
    }

    private func chartNote(_ data: ChartData) -> some View {
        var parts: [String] = []
        if data.truncated {
            parts.append(
                String(localized: "dashboard.firstPoints", defaultValue: "First \(ChartData.maxPoints) points"))
        }
        if data.skipped > 0 {
            parts.append(
                String(
                    AttributedString(
                        localized: "dashboard.rowsWithoutAValue",
                        defaultValue: "^[\(data.skipped) row](inflect: true) without a value"
                    ).characters))
        }
        return Text(parts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
    }
}

/// Rows in the same grid as the Documents view. Copies are exact, never the grid's previews (DOC-06): ⌘C copies the
/// selected rows as shell syntax, and the menu offers every format (TSV defuses spreadsheet formulas).
struct WidgetTable: View {
    /// Up to this many rows the grid is built right away (no empty flash); more are built off the main actor.
    static let immediateRows = 50

    let rows: [BSONDocument]
    let truncated: Bool
    @State private var grid: GridData
    /// The rows `grid` was built from: until a rebuild finishes, a copy reads these, as the grid shows them.
    @State private var gridRows: [BSONDocument]
    @State private var selection: IndexSet = []
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)

    init(rows: [BSONDocument], truncated: Bool) {
        self.rows = rows
        self.truncated = truncated
        let immediate = rows.count <= Self.immediateRows
        _grid = State(initialValue: immediate ? DocumentGrid.build(from: rows, revision: rows.hashValue) : .empty)
        _gridRows = State(initialValue: immediate ? rows : [])
    }

    var body: some View {
        if rows.isEmpty {
            Text(String(localized: "dashboard.noRows", defaultValue: "No rows")).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                DataGrid(
                    data: grid, dataFontSize: DataFontSize(CGFloat(dataFontPoints)), selection: $selection,
                    copyText: { [gridRows] selected in Self.copyText(selected, of: gridRows) },
                    menuItems: { [gridRows] selected in Self.menu(for: selected, rows: gridRows) },
                    copyCell: { [gridRows] cell in AggregationView.copyCell(cell, of: gridRows) })
                if truncated {
                    Text(String(localized: "dashboard.firstRows", defaultValue: "First \(rows.count) rows")).font(
                        .caption
                    ).foregroundStyle(.secondary)
                }
            }
            .task(id: rows) {
                // New results in the same card (a refresh): rebuild, small ones right away.
                grid =
                    rows.count <= Self.immediateRows
                    ? DocumentGrid.build(from: rows, revision: rows.hashValue)
                    : await DocumentGrid.make(from: rows, revision: rows.hashValue)
                gridRows = rows
            }
        }
    }

    /// ⌘C: the selected rows as shell syntax, with every value exact.
    static func copyText(_ selected: IndexSet, of rows: [BSONDocument]) -> String {
        AggregationView.copyText(selected, of: rows, as: .shell)
    }

    /// The table's context menu: the selected rows in every copy format.
    static func menu(for selected: IndexSet, rows: [BSONDocument], pasteboard: NSPasteboard = .general)
        -> [GridMenuItem]
    {
        AggregationView.resultMenu(for: selected, documents: rows, pasteboard: pasteboard)
    }
}

/// Swift Charts for a widget: one x type per chart (text, number or date), series by color. Live under the pointer: the
/// points at the x it's nearest (the slice or cell it's over) stand out and a popover gives their values; a donut's
/// slice comes forward and its value shows in the middle.
struct DashboardChart: View {
    let data: ChartData
    let mark: ChartSpec.Mark

    /// The points under the pointer, in data order.
    @State private var hovered: [Int]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `hovered` seeds the pointer's points once (snapshots of the hover state); the pointer drives them after.
    init(data: ChartData, mark: ChartSpec.Mark, hovered: [Int] = []) {
        self.data = data
        self.mark = mark
        _hovered = State(initialValue: hovered)
    }

    var body: some View {
        plot
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(.rect)
                        // Only the pointer reads it; VoiceOver reads each mark's own label.
                        .accessibilityHidden(true)
                        .onContinuousHover { phase in
                            var found: [Int] = []
                            if case .active(let location) = phase, let frame = proxy.plotFrame {
                                found = hits(at: location, proxy: proxy, plot: geometry[frame])
                            }
                            // Only when it changes: the pointer moves far more often than what's under it.
                            if found != hovered { hovered = found }
                        }
                }
            }
            .chartBackground { proxy in
                if mark == .pie, let index = hovered.first, data.points.indices.contains(index) {
                    GeometryReader { geometry in
                        if let frame = proxy.plotFrame {
                            let plot = geometry[frame]
                            DonutCenter(point: data.points[index], hasSeries: data.hasSeries)
                                .frame(maxWidth: min(plot.width, plot.height) * Self.innerRatio * 0.9)
                                .position(x: plot.midX, y: plot.midY)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: hovered)
    }

    @ViewBuilder private var plot: some View {
        switch data.kind {
        case .text: chart { .value(String(localized: "dashboard.label", defaultValue: "Label"), $0.label) }
        case .number where data.binSize != nil && mark == .bar: binnedBars
        case .number: chart { .value(String(localized: "dashboard.value", defaultValue: "Value"), $0.number ?? 0) }
        case .date: chart { .value(String(localized: "dashboard.date", defaultValue: "Date"), $0.date ?? .distantPast) }
        }
    }

    /// A donut's hole, as a share of its radius.
    static let innerRatio: CGFloat = 0.55

    private var points: [(offset: Int, element: ChartData.Point)] { Array(data.points.enumerated()) }

    /// Whether `index` is set back because the pointer is over other points.
    private func isDimmed(_ index: Int) -> Bool { !hovered.isEmpty && !hovered.contains(index) }

    /// Number bins as bars across their ranges.
    private var binnedBars: some View {
        let size = data.binSize ?? 1
        let name = String(localized: "dashboard.value", defaultValue: "Value")
        return Chart {
            ForEach(points, id: \.offset) { item in
                let point = item.element
                let lower = point.number ?? 0
                // The bin as one x value: with xStart/xEnd a bar is a strip at its value, not a column from zero.
                let bar = BarMark(
                    x: .value(name, lower..<(lower + size)),
                    y: .value(String(localized: "dashboard.count", defaultValue: "Count"), point.y)
                )
                .opacity(isDimmed(item.offset) ? Self.dimmed : 1)
                .accessibilityLabel(Self.markLabel(point))
                // By series only when there are several: a series of one would add a legend with a nameless dot.
                if data.hasSeries {
                    bar.foregroundStyle(
                        by: .value(String(localized: "dashboard.series", defaultValue: "Series"), point.series ?? ""))
                } else {
                    bar
                }
            }
            if let first = hovered.first, data.points.indices.contains(first) {
                let lower = data.points[first].number ?? 0
                popover(RuleMark(x: .value(name, lower + size / 2)).foregroundStyle(.clear))
            }
        }
    }

    /// How far points not under the pointer fade.
    private static let dimmed = 0.35

    /// What VoiceOver reads for a mark: its category (and series) with its value, "paid: 3" (QA F-M12-6: marks
    /// carried only their category). In the label: Swift Charts doesn't pass a mark's accessibility value on.
    static func markLabel(_ point: ChartData.Point) -> String {
        let name = [point.label, point.series].compactMap { $0 }.joined(separator: ", ")
        let value = point.y.formatted()
        return String(localized: "dashboard.markLabel", defaultValue: "\(name): \(value)")
    }

    private func chart<X: Plottable>(_ x: @escaping (ChartData.Point) -> PlottableValue<X>) -> some View {
        Chart {
            ForEach(points, id: \.offset) { item in
                let point = item.element
                if mark == .heatmap {
                    // Columns by category, rows by series, color by value.
                    RectangleMark(
                        x: x(point),
                        y: .value(String(localized: "dashboard.series", defaultValue: "Series"), point.series ?? "")
                    )
                    .foregroundStyle(by: .value(String(localized: "dashboard.value", defaultValue: "Value"), point.y))
                    .opacity(isDimmed(item.offset) ? Self.dimmed : 1)
                    .accessibilityLabel(Self.markLabel(point))
                } else if mark == .pie {
                    SectorMark(
                        angle: .value(String(localized: "dashboard.value", defaultValue: "Value"), point.y),
                        innerRadius: .ratio(Self.innerRatio),
                        // The slice under the pointer comes forward.
                        outerRadius: .ratio(hovered.contains(item.offset) ? 1 : 0.92), angularInset: 1
                    )
                    .foregroundStyle(
                        by: .value(String(localized: "dashboard.label", defaultValue: "Label"), point.label)
                    )
                    .opacity(isDimmed(item.offset) ? Self.dimmed : 1)
                    .accessibilityLabel(Self.markLabel(point))
                } else if data.hasSeries {
                    marks(x(point), point.y, index: item.offset).foregroundStyle(
                        by: .value(String(localized: "dashboard.series", defaultValue: "Series"), point.series ?? "")
                    )
                    .accessibilityLabel(Self.markLabel(point))
                } else {
                    marks(x(point), point.y, index: item.offset)
                        .accessibilityLabel(Self.markLabel(point))
                }
            }
            if mark != .pie, let first = hovered.first, data.points.indices.contains(first) {
                hoverMarks(x, first: first)
            }
        }
    }

    @ChartContentBuilder
    private func marks<X: Plottable>(_ x: PlottableValue<X>, _ y: Double, index: Int) -> some ChartContent {
        let value = PlottableValue.value(String(localized: "dashboard.value", defaultValue: "Value"), y)
        switch mark {
        case .bar, .pie, .heatmap: BarMark(x: x, y: value).opacity(isDimmed(index) ? Self.dimmed : 1)
        case .line: LineMark(x: x, y: value)
        case .area: AreaMark(x: x, y: value).opacity(hovered.isEmpty ? 1 : 0.8)
        case .point:
            PointMark(x: x, y: value)
                .symbolSize(hovered.contains(index) ? 120 : 40)
                .opacity(isDimmed(index) ? 0.5 : 1)
        }
    }

    /// A guide at the x under the pointer, carrying the popover; on lines and areas a dot on each point there.
    @ChartContentBuilder
    private func hoverMarks<X: Plottable>(
        _ x: @escaping (ChartData.Point) -> PlottableValue<X>, first: Int
    ) -> some ChartContent {
        let guide = mark == .line || mark == .area || mark == .point
        popover(
            RuleMark(x: x(data.points[first]))
                .foregroundStyle(guide ? AnyShapeStyle(.secondary) : AnyShapeStyle(.clear))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
        )
        if mark == .line || mark == .area {
            ForEach(hovered, id: \.self) { index in
                let point = data.points[index]
                let dot = PointMark(
                    x: x(point), y: .value(String(localized: "dashboard.value", defaultValue: "Value"), point.y)
                )
                .symbolSize(70)
                // By series only when there are several: a series of one would add a legend of its own.
                if data.hasSeries {
                    dot.foregroundStyle(
                        by: .value(String(localized: "dashboard.series", defaultValue: "Series"), point.series ?? ""))
                } else {
                    dot
                }
            }
        }
    }

    private func popover(_ rule: some ChartContent) -> some ChartContent {
        rule.annotation(
            position: .top, spacing: Spacing.xxs,
            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
        ) {
            ChartPopover(points: hovered.compactMap { data.points.indices.contains($0) ? data.points[$0] : nil })
        }
    }

    // MARK: Hit testing

    /// The points under `location`: the slice or cell it's over, or every point at the x position nearest it (a
    /// scatter's nearest point).
    private func hits(at location: CGPoint, proxy: ChartProxy, plot: CGRect) -> [Int] {
        switch mark {
        case .pie:
            let index = Self.sector(
                at: location, center: CGPoint(x: plot.midX, y: plot.midY), radius: min(plot.width, plot.height) / 2,
                innerRatio: Self.innerRatio, values: data.points.map(\.y))
            return index.map { [$0] } ?? []
        default:
            guard plot.contains(location) else { return [] }
            let xs = data.points.map { xPosition(of: $0, proxy: proxy) }
            let local = CGPoint(x: location.x - plot.minX, y: location.y - plot.minY)
            if mark == .point || mark == .heatmap {
                let ys = data.points.map { point -> CGFloat? in
                    mark == .heatmap
                        ? proxy.position(forY: point.series ?? "") : proxy.position(forY: point.y)
                }
                return Self.nearest(xs: xs, ys: ys, to: local).map { [$0] } ?? []
            }
            return Self.nearest(xs, to: local.x)
        }
    }

    /// Where `point` sits across the plot, as Swift Charts placed it.
    private func xPosition(of point: ChartData.Point, proxy: ChartProxy) -> CGFloat? {
        switch data.kind {
        case .text: proxy.position(forX: point.label)
        case .number where data.binSize != nil && mark == .bar:
            proxy.position(forX: (point.number ?? 0) + (data.binSize ?? 1) / 2)
        case .number: proxy.position(forX: point.number ?? 0)
        case .date: proxy.position(forX: point.date ?? .distantPast)
        }
    }

    /// The points at the x position nearest `x`: all of them, when several series share it.
    static func nearest(_ positions: [CGFloat?], to x: CGFloat) -> [Int] {
        guard let best = positions.compactMap({ $0 }).min(by: { abs($0 - x) < abs($1 - x) }) else { return [] }
        return positions.indices.filter { positions[$0].map { abs($0 - best) < 0.5 } ?? false }
    }

    /// The point nearest `location` in both directions.
    static func nearest(xs: [CGFloat?], ys: [CGFloat?], to location: CGPoint) -> Int? {
        zip(xs, ys).enumerated()
            .compactMap { index, position -> (Int, CGFloat)? in
                guard let x = position.0, let y = position.1 else { return nil }
                let dx = x - location.x
                let dy = y - location.y
                return (index, dx * dx + dy * dy)
            }
            .min { $0.1 < $1.1 }?.0
    }

    /// The slice of a donut (drawn clockwise from 12 o'clock) under `point`; nil in the hole or outside.
    static func sector(
        at point: CGPoint, center: CGPoint, radius: CGFloat, innerRatio: CGFloat, values: [Double]
    ) -> Int? {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance <= radius, distance >= radius * innerRatio else { return nil }
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else { return nil }
        var angle = Double(atan2(dx, -dy))  // clockwise from the top: screen y grows downward
        if angle < 0 { angle += 2 * .pi }
        var end = 0.0
        for (index, value) in values.enumerated() {
            end += max(value, 0) / total * 2 * .pi
            if angle < end { return index }
        }
        return values.indices.last
    }
}

/// The values under the pointer: the x label, then each point's value (named by its series when there are several).
private struct ChartPopover: View {
    let points: [ChartData.Point]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if let first = points.first {
                Text(verbatim: first.label).font(.caption.weight(.semibold)).lineLimit(1)
            }
            ForEach(points, id: \.self) { point in
                HStack(spacing: Spacing.xs) {
                    if let series = point.series, !series.isEmpty {
                        Text(verbatim: series).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(verbatim: point.y.formatted()).monospacedDigit()
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(.regularMaterial, in: .rect(cornerRadius: Radius.field))
        .overlay(RoundedRectangle(cornerRadius: Radius.field).strokeBorder(Color(nsColor: .separatorColor)))
        .fixedSize()
    }
}

/// A donut's hovered slice, in its hole: the slice's name and value.
private struct DonutCenter: View {
    let point: ChartData.Point
    let hasSeries: Bool

    var body: some View {
        VStack(spacing: Spacing.xxs) {
            Text(verbatim: point.y.formatted()).font(.title2.weight(.semibold)).monospacedDigit()
            Text(verbatim: point.label).font(.caption).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .multilineTextAlignment(.center)
        .accessibilityHidden(true)
    }
}
