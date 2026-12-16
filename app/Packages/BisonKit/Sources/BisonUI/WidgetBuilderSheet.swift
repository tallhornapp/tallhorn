import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI

/// Adds or edits a widget (DSH-06, DSH-08), like Atlas Charts' chart builder: the data source and its sampled
/// fields on the left, what to show and how (encode, filter, options) in the middle, and a live preview on the
/// right. "Query" switches to typing the query instead; switching back restores the build.
struct WidgetBuilderSheet: View {
    @Bindable var builder: WidgetBuilderModel
    let save: () -> Void
    let cancel: () -> Void
    /// The middle pane's tab to start on (snapshots show each).
    var initialTab = BuilderEncodePane.Tab.encode

    static let dataWidth: CGFloat = 250
    static let encodeWidth: CGFloat = 340

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                if builder.draft.kind != .text {
                    BuilderDataPane(builder: builder, showsFields: builder.draft.isBuilt)
                        .frame(width: Self.dataWidth)
                    Divider()
                }
                Group {
                    if builder.draft.isBuilt || builder.draft.kind == .text {
                        BuilderEncodePane(builder: builder, initialTab: initialTab)
                    } else {
                        BuilderQueryPane(builder: builder)
                    }
                }
                .frame(width: Self.encodeWidth)
                Divider()
                BuilderPreviewPane(builder: builder)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(minWidth: 900, idealWidth: 1_120, minHeight: 560, idealHeight: 720)
        .task { await builder.start() }
        // Connecting from the builder may ask about an SSH server's key (CONN-16): asked from inside this sheet, since
        // the window can't show another over it. Only the prompt's buttons answer it.
        .sheet(item: Binding(get: { builder.hostKeyPrompt }, set: { _ in })) { prompt in
            HostKeyPromptSheet(prompt: prompt) { trust in builder.answerHostKey(prompt, trust: trust) }
        }
        .accessibilityContainer(
            AXID.Dashboard.Editor.sheet, label: String(localized: "widgetBuilderSheet.widget", defaultValue: "Widget"))
    }

    private var header: some View {
        HStack(spacing: Spacing.m) {
            TextField(
                String(localized: "widgetBuilderSheet.title", defaultValue: "Title"), text: $builder.draft.title,
                prompt: Text(builder.suggestedTitle)
            )
            .textFieldStyle(.roundedBorder)
            .font(.headline)
            .frame(maxWidth: 420)
            .accessibilityIdentifier(AXID.Dashboard.Editor.title)
            Spacer()
            if builder.draft.kind != .text {
                Picker(String(localized: "widgetBuilderSheet.mode", defaultValue: "Mode"), selection: modeBinding) {
                    Text(String(localized: "widgetBuilderSheet.build", defaultValue: "Build")).tag(true)
                    Text(String(localized: "common.query", defaultValue: "Query")).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(
                    String(
                        localized: "widgetBuilderSheet.buildTheWidgetFrom",
                        defaultValue: "Build the widget from fields, or type its query")
                )
                .accessibilityIdentifier(AXID.Dashboard.Editor.builderMode)
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
    }

    /// Build → Query writes the generated pipeline as the query; Query → Build returns to the build as it was.
    private var modeBinding: Binding<Bool> {
        Binding(
            get: { builder.draft.isBuilt },
            set: { built in
                if built { builder.draft.isBuilt = true } else { builder.convertToQuery() }
            })
    }

    private var footer: some View {
        HStack(spacing: Spacing.m) {
            Picker(
                String(localized: "widgetBuilderSheet.width", defaultValue: "Width"), selection: $builder.draft.width
            ) {
                ForEach(DashboardWidget.widths, id: \.self) { columns in
                    Text(
                        String(
                            localized: "widgetBuilderSheet.ofColumns",
                            defaultValue: "\(columns) of \(DashboardWidget.columns) columns")
                    ).tag(columns)
                }
            }
            .fixedSize()
            .accessibilityIdentifier(AXID.Dashboard.Editor.width)
            Picker(
                String(localized: "widgetBuilderSheet.height", defaultValue: "Height"), selection: $builder.draft.height
            ) {
                ForEach(DashboardWidget.Height.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier(AXID.Dashboard.Editor.height)
            Spacer()
            if let problem = builder.problem {
                Label(problem, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier(AXID.Dashboard.Editor.problem)
            }
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(AXID.Dashboard.Editor.cancel)
            Button(
                builder.draft.isNew
                    ? String(localized: "widgetBuilderSheet.add", defaultValue: "Add")
                    : String(localized: "common.save", defaultValue: "Save"), action: save
            )
            .keyboardShortcut(.defaultAction)
            .disabled(builder.problem != nil)
            .accessibilityIdentifier(AXID.Dashboard.Editor.save)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
    }
}

// MARK: - Data

/// Where the data comes from: connection, database and collection menus, then the sampled fields.
private struct BuilderDataPane: View {
    @Bindable var builder: WidgetBuilderModel
    let showsFields: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            source(String(localized: "common.connection", defaultValue: "Connection"), AXID.Dashboard.Editor.connection)
            {
                Picker(String(localized: "common.connection", defaultValue: "Connection"), selection: connectionBinding)
                {
                    Text(String(localized: "widgetBuilderSheet.choose", defaultValue: "Choose…")).tag(UUID?.none)
                    ForEach(builder.connections) { node in Text(node.profile.name).tag(UUID?.some(node.id)) }
                }
            }
            source(
                String(localized: "widgetBuilderSheet.database", defaultValue: "Database"),
                AXID.Dashboard.Editor.database
            ) {
                Picker(
                    String(localized: "widgetBuilderSheet.database", defaultValue: "Database"),
                    selection: databaseBinding
                ) {
                    Text(String(localized: "widgetBuilderSheet.choose", defaultValue: "Choose…")).tag("")
                    ForEach(options(builder.databases, current: builder.draft.database), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .disabled(builder.connectionID == nil)
            }
            source(
                String(localized: "widgetBuilderSheet.collection", defaultValue: "Collection"),
                AXID.Dashboard.Editor.collection
            ) {
                Picker(
                    String(localized: "widgetBuilderSheet.collection", defaultValue: "Collection"),
                    selection: collectionBinding
                ) {
                    Text(
                        showsFields
                            ? String(localized: "widgetBuilderSheet.choose", defaultValue: "Choose…")
                            : String(
                                localized: "widgetBuilderSheet.namedInTheQuery", defaultValue: "Named in the query")
                    ).tag("")
                    ForEach(options(builder.collections, current: builder.draft.collection), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .disabled(builder.draft.database.isEmpty)
            }
            if showsFields {
                Divider().padding(.vertical, Spacing.xs)
                fields
            } else {
                Spacer()
            }
        }
        .padding(Spacing.m)
    }

    /// The current value stays selectable even before the lists load (or when it's gone from the server).
    private func options(_ list: [String], current: String) -> [String] {
        current.isEmpty || list.contains(current) ? list : [current] + list
    }

    private func source(_ title: String, _ identifier: String, @ViewBuilder picker: () -> some View)
        -> some View
    {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            picker().labelsHidden().accessibilityIdentifier(identifier)
        }
    }

    private var connectionBinding: Binding<UUID?> {
        Binding(get: { builder.connectionID }, set: { id in if let id { Task { await builder.chooseConnection(id) } } })
    }

    private var databaseBinding: Binding<String> {
        Binding(get: { builder.draft.database }, set: { name in Task { await builder.chooseDatabase(name) } })
    }

    private var collectionBinding: Binding<String> {
        Binding(get: { builder.draft.collection }, set: { name in Task { await builder.chooseCollection(name) } })
    }

    @ViewBuilder private var fields: some View {
        HStack {
            Text(String(localized: "widgetBuilderSheet.fields", defaultValue: "Fields")).font(.headline)
            Spacer()
            if let sample = builder.schema.value?.sampleSize {
                Text(String(localized: "widgetBuilderSheet.sampled", defaultValue: "\(sample) sampled"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(
                        String(
                            localized: "widgetBuilderSheet.fieldsComeFromA",
                            defaultValue: "Fields come from a random sample of documents; rare fields may be missing."))
            }
        }
        SearchField(
            text: $builder.fieldSearch, systemImage: "line.3.horizontal.decrease.circle",
            clearLabel: String(localized: "documents.clearFilter", defaultValue: "Clear Filter")
        ) {
            TextField(
                String(localized: "widgetBuilderSheet.search", defaultValue: "Search"), text: $builder.fieldSearch,
                prompt: Text(String(localized: "widgetBuilderSheet.filterFields", defaultValue: "Filter fields"))
            )
            .accessibilityIdentifier(AXID.Dashboard.Editor.fieldSearch)
        }
        // Its ideal height, so the flexible field list below can't squeeze it by a fraction of a point.
        .fixedSize(horizontal: false, vertical: true)
        switch builder.schema {
        case .idle:
            placeholder(
                String(
                    localized: "widgetBuilderSheet.chooseACollectionTo",
                    defaultValue: "Choose a collection to see its fields."))
        case .loading:
            DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let problem):
            placeholder(problem.title)
        case .loaded:
            List(builder.fields, id: \.path) { field in FieldRow(field: field, builder: builder) }
                .listStyle(.inset)
                .accessibilityIdentifier(AXID.Dashboard.Editor.fields)
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, Spacing.s)
    }
}

/// One sampled field: its type, name (indented by depth) and how often it's present. Drag it onto a channel, or
/// use its menu.
private struct FieldRow: View {
    let field: FieldSchema
    let builder: WidgetBuilderModel

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: FieldKind(field).symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(field.name)
                .font(Typography.data())
                .lineLimit(1)
            Spacer(minLength: Spacing.xs)
            if field.presence < 0.995 {
                Text(field.presence.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.leading, CGFloat(field.components.count - 1) * Spacing.m)
        .help(
            String(
                localized: "widgetBuilderSheet.fieldHelp", defaultValue: "\(field.path) · \(field.typeSummary)")
        )
        .draggable(field.path)
        .contextMenu {
            Button(String(localized: "widgetBuilderSheet.useAsCategory", defaultValue: "Use as Category")) {
                builder.setCategory(field.path)
            }
            Button(String(localized: "widgetBuilderSheet.addAsValue", defaultValue: "Add as Value")) {
                builder.addMeasure(field.path)
            }
            Button(String(localized: "widgetBuilderSheet.useAsSeries", defaultValue: "Use as Series")) {
                builder.setSeries(field.path)
            }
            Divider()
            Button(String(localized: "widgetBuilderSheet.addFilter", defaultValue: "Add Filter")) {
                builder.addFilter(field.path)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            String(
                localized: "widgetBuilderSheet.fieldAccessibilityLabel",
                defaultValue: "\(field.path), \(field.typeSummary)")
        )
        .accessibilityIdentifier(AXID.Dashboard.Editor.fieldRow(field.path))
    }
}

extension FieldKind {
    /// One symbol per value type, as in the schema view.
    var symbol: String {
        switch self {
        case .number: "number"
        case .date: "calendar"
        case .string: "textformat"
        case .bool: "checkmark.square"
        case .objectId: "key"
        case .array: "list.bullet"
        case .document: "curlybraces"
        case .other: "questionmark.square.dashed"
        }
    }
}

// MARK: - Query mode

/// Typing the query instead (the escape hatch): the Query Builder editor plus the settings that name its rows.
private struct BuilderQueryPane: View {
    @Bindable var builder: WidgetBuilderModel
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            TypePicker(builder: builder)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(String(localized: "common.query", defaultValue: "Query")).font(.subheadline.weight(.semibold))
                CodeField(
                    text: $builder.draft.query,
                    placeholder: "db.orders.aggregate([{ $group: { _id: \"$status\", n: { $sum: 1 } } }])",
                    fontSize: DataFontSize(CGFloat(dataFontPoints)), maxLines: 40, fillsHeight: true,
                    highlight: QueryBar.highlight, returnInsertsNewline: true,
                    accessibilityLabel: String(localized: "common.query", defaultValue: "Query"),
                    accessibilityIdentifier: AXID.Dashboard.Editor.query
                )
                // A fixed height, as in the Query Builder: sized to its text, the editor re-measures in a loop.
                .frame(height: 200)
            }
            Form {
                Picker(
                    String(localized: "widgetBuilderSheet.rows", defaultValue: "Rows"), selection: $builder.draft.limit
                ) {
                    ForEach(WidgetDraft.limits, id: \.self) { Text($0.formatted()).tag($0) }
                }
                .accessibilityIdentifier(AXID.Dashboard.Editor.limit)
                switch builder.draft.kind {
                case .chart:
                    field(
                        String(localized: "widgetBuilderSheet.xAxis", defaultValue: "X Axis"), $builder.draft.x,
                        prompt: "_id", AXID.Dashboard.Editor.x)
                    field(
                        String(localized: "widgetBuilderSheet.yAxis", defaultValue: "Y Axis"), $builder.draft.y,
                        prompt: String(localized: "widgetBuilderSheet.countOfRows", defaultValue: "Count of rows"),
                        AXID.Dashboard.Editor.y)
                    field(
                        String(localized: "widgetBuilderSheet.series", defaultValue: "Series"), $builder.draft.series,
                        prompt: String(localized: "widgetBuilderSheet.none", defaultValue: "None"),
                        AXID.Dashboard.Editor.series)
                case .table:
                    field(
                        String(localized: "common.columns", defaultValue: "Columns"), $builder.draft.columns,
                        prompt: String(localized: "widgetBuilderSheet.allFields", defaultValue: "All fields"),
                        AXID.Dashboard.Editor.columns)
                case .metric:
                    field(
                        String(localized: "common.field", defaultValue: "Field"), $builder.draft.field,
                        prompt: String(
                            localized: "widgetBuilderSheet.theCountOrThe",
                            defaultValue: "The count, or the first number"), AXID.Dashboard.Editor.field)
                    field(
                        String(localized: "widgetBuilderSheet.unit", defaultValue: "Unit"), $builder.draft.unit,
                        prompt: String(localized: "widgetBuilderSheet.none", defaultValue: "None"),
                        AXID.Dashboard.Editor.unit)
                case .text:
                    EmptyView()
                }
            }
            .formStyle(.columns)
            Spacer(minLength: 0)
        }
        .padding(Spacing.m)
    }

    private func field(_ label: String, _ text: Binding<String>, prompt: String, _ identifier: String) -> some View {
        LabeledContent {
            TextField(label, text: text, prompt: Text(prompt))
                .labelsHidden()
                .font(Typography.data())
                .accessibilityIdentifier(identifier)
        } label: {
            Text(label).font(.body)
        }
    }
}

// MARK: - Preview

/// The widget as it will look, re-run a moment after each change; the last result stays while the next one runs.
private struct BuilderPreviewPane: View {
    let builder: WidgetBuilderModel
    @State private var showsPipeline = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Text(String(localized: "widgetBuilderSheet.preview", defaultValue: "Preview")).font(.headline)
                Spacer()
                if builder.isPreviewing { ProgressView().controlSize(.small) }
                if let duration = builder.previewDuration, case .loaded = builder.preview {
                    Text(duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            content
                .padding(Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: Radius.card))
                .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Color(nsColor: .separatorColor)))
                .opacity(builder.isPreviewing ? 0.6 : 1)
                .accessibilityContainer(
                    AXID.Dashboard.Editor.preview,
                    label: String(localized: "widgetBuilderSheet.preview", defaultValue: "Preview"))
            if builder.draft.isBuilt, let pipeline = builder.pipelineText {
                DisclosureGroup(
                    String(localized: "widgetBuilderSheet.pipeline", defaultValue: "Pipeline"),
                    isExpanded: $showsPipeline
                ) {
                    VStack(alignment: .trailing, spacing: Spacing.xs) {
                        ScrollView {
                            Text(pipeline)
                                .font(Typography.data())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 160)
                        HStack {
                            Button(String(localized: "common.copy", defaultValue: "Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(pipeline, forType: .string)
                            }
                            Button(String(localized: "widgetBuilderSheet.editAsQuery", defaultValue: "Edit as Query")) {
                                builder.convertToQuery()
                            }
                            .help(
                                String(
                                    localized: "widgetBuilderSheet.typeTheQueryYourself",
                                    defaultValue: "Type the query yourself, starting from this pipeline")
                            )
                            .accessibilityIdentifier(AXID.Dashboard.Editor.editAsQuery)
                        }
                        .controlSize(.small)
                    }
                }
                .accessibilityContainer(
                    AXID.Dashboard.Editor.pipeline,
                    label: String(localized: "widgetBuilderSheet.pipeline", defaultValue: "Pipeline"))
            }
        }
        .padding(Spacing.m)
    }

    @ViewBuilder private var content: some View {
        if builder.draft.kind == .text {
            ScrollView {
                Text(DashboardMarkdown.render(builder.draft.text)).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            switch builder.preview {
            case .idle:
                ContentUnavailableView(
                    String(localized: "widgetBuilderSheet.nothingToShowYet", defaultValue: "Nothing to Show Yet"),
                    systemImage: builder.type.symbol,
                    description: Text(
                        builder.problem
                            ?? String(
                                localized: "widgetBuilderSheet.chooseFieldsToSee",
                                defaultValue: "Choose fields to see the widget.")))
            case .loading:
                DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout.weight(.semibold))
                    Text(problem.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            case .loaded(let content):
                if let widget = builder.widget {
                    WidgetContentView(content: content, widget: widget)
                }
            }
        }
    }
}

extension WidgetType {
    var title: String {
        switch self {
        case .bar: String(localized: "widgetBuilderSheet.bar", defaultValue: "Bar")
        case .line: String(localized: "widgetBuilderSheet.line", defaultValue: "Line")
        case .area: String(localized: "widgetBuilderSheet.area", defaultValue: "Area")
        case .scatter: String(localized: "widgetBuilderSheet.scatter", defaultValue: "Scatter")
        case .pie: String(localized: "widgetBuilderSheet.donut", defaultValue: "Donut")
        case .heatmap: String(localized: "widgetBuilderSheet.heatmap", defaultValue: "Heatmap")
        case .number: String(localized: "widgetBuilderSheet.number", defaultValue: "Number")
        case .table: String(localized: "widgetBuilderSheet.table", defaultValue: "Table")
        case .text: String(localized: "widgetBuilderSheet.text", defaultValue: "Text")
        }
    }

    var symbol: String {
        switch self {
        case .bar: "chart.bar"
        case .line: "chart.xyaxis.line"
        case .area: "chart.line.uptrend.xyaxis"
        case .scatter: "chart.dots.scatter"
        case .pie: "chart.pie"
        case .heatmap: "square.grid.3x3.fill"
        case .number: "number"
        case .table: "tablecells"
        case .text: "text.alignleft"
        }
    }
}

/// The widget types as tiles, like a chart gallery.
struct TypePicker: View {
    @Bindable var builder: WidgetBuilderModel

    private let columns = Array(repeating: GridItem(.flexible(), spacing: Spacing.xs), count: 5)

    var body: some View {
        LazyVGrid(columns: columns, spacing: Spacing.xs) {
            ForEach(WidgetType.allCases, id: \.self) { type in
                let selected = builder.type == type
                Button {
                    builder.type = type
                } label: {
                    VStack(spacing: Spacing.xxs) {
                        Image(systemName: type.symbol).font(.title3).frame(height: 22)
                        Text(type.title).font(.caption).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.xs)
                    .background(
                        selected ? Color.accentColor.opacity(0.18) : Color.clear, in: .rect(cornerRadius: Radius.field)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.field)
                            .strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? Color.accentColor : .primary)
                .help(type.title)
                .accessibilityLabel(type.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(AXID.Dashboard.Editor.type(type.rawValue))
            }
        }
    }
}

extension ChartSpec.Mark {
    var title: String {
        switch self {
        case .bar: String(localized: "widgetBuilderSheet.bar", defaultValue: "Bar")
        case .line: String(localized: "widgetBuilderSheet.line", defaultValue: "Line")
        case .area: String(localized: "widgetBuilderSheet.area", defaultValue: "Area")
        case .point: String(localized: "widgetBuilderSheet.points", defaultValue: "Points")
        case .pie: String(localized: "widgetBuilderSheet.pie", defaultValue: "Pie")
        case .heatmap: String(localized: "widgetBuilderSheet.heatmap", defaultValue: "Heatmap")
        }
    }
}
