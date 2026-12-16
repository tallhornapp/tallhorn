import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// What the widget shows (DSH-08): the type, then Encode (fields on channels), Filter and Options tabs.
struct BuilderEncodePane: View {
    @Bindable var builder: WidgetBuilderModel
    @State private var tab: Tab

    init(builder: WidgetBuilderModel, initialTab: Tab = .encode) {
        self.builder = builder
        _tab = State(initialValue: initialTab)
    }

    enum Tab: Hashable {
        case encode, filter, options
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            TypePicker(builder: builder)
            if builder.draft.kind == .text {
                TextEditor(text: $builder.draft.text)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(Spacing.xs)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Radius.field))
                    .overlay(RoundedRectangle(cornerRadius: Radius.field).strokeBorder(Color(nsColor: .separatorColor)))
                    .accessibilityLabel(String(localized: "widgetBuilderEncode.text", defaultValue: "Text"))
                    .accessibilityIdentifier(AXID.Dashboard.Editor.text)
                Text(
                    String(
                        localized: "widgetBuilderEncode.markdownBoldItalicCode",
                        defaultValue: "Markdown: **bold**, *italic*, `code`. Links are removed.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Picker(String(localized: "widgetBuilderEncode.section", defaultValue: "Section"), selection: $tab) {
                    Text(String(localized: "widgetBuilderEncode.encode", defaultValue: "Encode")).tag(Tab.encode)
                    Text(filterTitle).tag(Tab.filter)
                    Text(String(localized: "common.options", defaultValue: "Options")).tag(Tab.options)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier(AXID.Dashboard.Editor.tab)
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        switch tab {
                        case .encode: EncodeSection(builder: builder)
                        case .filter: FilterSection(builder: builder)
                        case .options: OptionsSection(builder: builder)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(Spacing.m)
    }

    private var filterTitle: String {
        let count = builder.draft.chart.filters.count
        return count == 0
            ? String(localized: "widgetBuilderEncode.filterLabel", defaultValue: "Filter")
            : String(localized: "widgetBuilderEncode.filter", defaultValue: "Filter (\(count))")
    }
}

// MARK: - Encode

private struct EncodeSection: View {
    @Bindable var builder: WidgetBuilderModel

    var body: some View {
        let chart = builder.draft.chart
        switch builder.type {
        case .bar, .line, .area:
            CategoryWell(
                title: String(localized: "widgetBuilderEncode.xAxis", defaultValue: "X Axis"), name: "x",
                dimension: chart.dimension, builder: builder,
                set: builder.setCategory, update: builder.updateCategory)
            MeasureWells(
                title: String(localized: "widgetBuilderEncode.yAxis", defaultValue: "Y Axis"), builder: builder,
                allowsMany: chart.series == nil)
            CategoryWell(
                title: String(localized: "widgetBuilderEncode.series", defaultValue: "Series"), name: "series",
                dimension: chart.series, builder: builder,
                set: builder.setSeries, update: builder.updateSeries, optional: true)
        case .pie:
            CategoryWell(
                title: String(localized: "widgetBuilderEncode.slices", defaultValue: "Slices"), name: "x",
                dimension: chart.dimension, builder: builder,
                set: builder.setCategory, update: builder.updateCategory)
            MeasureWells(
                title: String(localized: "widgetBuilderEncode.size", defaultValue: "Size"), builder: builder,
                allowsMany: false)
        case .heatmap:
            CategoryWell(
                title: String(localized: "common.columns", defaultValue: "Columns"), name: "x",
                dimension: chart.dimension, builder: builder,
                set: builder.setCategory, update: builder.updateCategory)
            CategoryWell(
                title: String(localized: "widgetBuilderEncode.rows", defaultValue: "Rows"), name: "series",
                dimension: chart.series, builder: builder,
                set: builder.setSeries, update: builder.updateSeries)
            MeasureWells(
                title: String(localized: "widgetBuilderEncode.color", defaultValue: "Color"), builder: builder,
                allowsMany: false)
        case .scatter:
            RawFieldWell(
                title: String(localized: "widgetBuilderEncode.xAxis", defaultValue: "X Axis"), index: 0,
                builder: builder)
            RawFieldWell(
                title: String(localized: "widgetBuilderEncode.yAxis", defaultValue: "Y Axis"), index: 1,
                builder: builder)
        case .number:
            MeasureWells(
                title: String(localized: "widgetBuilderEncode.value", defaultValue: "Value"), builder: builder,
                allowsMany: false)
        case .table:
            CategoryWell(
                title: String(localized: "widgetBuilderEncode.groupBy", defaultValue: "Group By"), name: "x",
                dimension: chart.dimension, builder: builder,
                set: builder.setCategory, update: builder.updateCategory, optional: true)
            if chart.dimension != nil {
                CategoryWell(
                    title: String(localized: "widgetBuilderEncode.thenBy", defaultValue: "Then By"), name: "series",
                    dimension: chart.series,
                    builder: builder, set: builder.setSeries, update: builder.updateSeries, optional: true)
            }
            MeasureWells(
                title: String(localized: "widgetBuilderEncode.values", defaultValue: "Values"), builder: builder,
                allowsMany: true)
            if !chart.isGrouped {
                Text(
                    String(
                        localized: "widgetBuilderEncode.withoutGroupingOrValues",
                        defaultValue: "Without grouping or values, the table lists documents. Choose their columns:")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                ForEach(0...chart.fields.count, id: \.self) { index in
                    RawFieldWell(
                        title: index == 0 ? String(localized: "common.columns", defaultValue: "Columns") : "",
                        index: index, builder: builder,
                        optional: true)
                }
            }
        case .text:
            EmptyView()
        }
    }
}

/// A labeled drop zone: the field in it (as a token), or a menu to choose one. Fields dragged from the list drop
/// here too.
private struct Well<Content: View>: View {
    let title: String
    let name: String
    let optional: Bool
    let onDrop: FieldDrop
    @ViewBuilder let content: () -> Content
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if !title.isEmpty {
                HStack(spacing: Spacing.xs) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if optional {
                        Text(String(localized: "widgetBuilderEncode.optional", defaultValue: "Optional")).font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            content()
                .padding(Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    isTargeted ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: Radius.field)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.field)
                        .strokeBorder(
                            isTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                            style: StrokeStyle(lineWidth: 1, dash: isTargeted ? [] : [4, 3]))
                )
                .dropDestination(for: String.self) { paths, _ in
                    guard let path = paths.first else { return false }
                    onDrop.action(path)
                    return true
                } isTargeted: {
                    isTargeted = $0
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(AXID.Dashboard.Editor.well(name))
    }
}

/// What a well does with a field dropped on it.
struct FieldDrop {
    let action: (String) -> Void
    init(_ action: @escaping (String) -> Void) { self.action = action }
}

/// A menu of the sampled fields (with their type), for choosing one without dragging.
private struct FieldMenu: View {
    let title: String
    let builder: WidgetBuilderModel
    let choose: (String) -> Void

    var body: some View {
        Menu {
            FieldMenuItems(fields: builder.schema.value?.fields ?? [], choose: choose)
        } label: {
            Label(title, systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

/// The sampled fields as menu items, each with its type's symbol.
struct FieldMenuItems: View {
    let fields: [FieldSchema]
    let choose: (String) -> Void

    var body: some View {
        if fields.isEmpty {
            Text(String(localized: "widgetBuilderEncode.noFieldsSampledYet", defaultValue: "No fields sampled yet"))
        }
        ForEach(fields, id: \.path) { field in
            Button(field.path, systemImage: FieldKind(field).symbol) { choose(field.path) }
        }
    }
}

/// A menu's inline choice among `options` (binnings, array reductions, aggregates).
struct OptionPicker<Option: Hashable>: View {
    let title: String
    @Binding var selection: Option
    let options: [Option]
    let label: (Option) -> String

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { Text(label($0)).tag($0) }
        }
        .pickerStyle(.inline)
    }
}

/// A category channel: the field, with how its values become categories (binning, array reduction).
private struct CategoryWell: View {
    let title: String
    let name: String
    let dimension: ChartDimension?
    let builder: WidgetBuilderModel
    let set: (String?) -> Void
    let update: ((inout ChartDimension) -> Void) -> Void
    var optional = false

    var body: some View {
        Well(title: title, name: name, optional: optional, onDrop: FieldDrop { set($0) }) {
            if let dimension {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: builder.kind(of: dimension.field).symbol).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(dimension.field).font(Typography.data()).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Spacing.xs)
                    binningMenu(dimension)
                    if builder.field(dimension.field)?.types.contains(where: { $0.type == .array }) == true
                        || dimension.array != .none
                    {
                        arrayMenu(dimension)
                    }
                    Button(
                        String(localized: "widgetBuilderEncode.remove", defaultValue: "Remove"),
                        systemImage: "xmark.circle.fill"
                    ) { set(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(
                        String(localized: "widgetBuilderEncode.removeField", defaultValue: "Remove \(dimension.field)"))
                }
            } else {
                FieldMenu(
                    title: String(localized: "widgetBuilderEncode.addField", defaultValue: "Add Field"),
                    builder: builder
                ) { set($0) }
            }
        }
    }

    @ViewBuilder private func binningMenu(_ dimension: ChartDimension) -> some View {
        let options = builder.binnings(for: dimension.field)
        if options.count > 1 {
            Menu {
                OptionPicker(
                    title: String(localized: "widgetBuilderEncode.group", defaultValue: "Group"),
                    selection: Binding(get: { dimension.binning }, set: { value in update { $0.binning = value } }),
                    options: options, label: \.title)
            } label: {
                Text(dimension.binning.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(
                String(
                    localized: "widgetBuilderEncode.howValuesBecomeCategories",
                    defaultValue: "How values become categories"))
        }
    }

    private func arrayMenu(_ dimension: ChartDimension) -> some View {
        Menu {
            OptionPicker(
                title: String(localized: "widgetBuilderEncode.array", defaultValue: "Array"),
                selection: Binding(get: { dimension.array }, set: { value in update { $0.array = value } }),
                options: ArrayReduction.choices, label: \.title)
        } label: {
            Text(dimension.array.title)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(String(localized: "widgetBuilderEncode.howAnArraysValues", defaultValue: "How an array's values count"))
    }
}

/// The value channel: one or more aggregations (count, sum of a field…).
private struct MeasureWells: View {
    let title: String
    let builder: WidgetBuilderModel
    let allowsMany: Bool

    var body: some View {
        let measures = builder.draft.chart.measures
        Well(
            title: title, name: "values", optional: false,
            onDrop: FieldDrop { builder.addMeasureOrReplace($0, allowsMany: allowsMany) }
        ) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if measures.isEmpty {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "number").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(
                            String(
                                localized: "widgetBuilderEncode.countOfDocuments", defaultValue: "Count of documents")
                        ).foregroundStyle(.secondary)
                        Spacer()
                        FieldMenu(
                            title: String(
                                localized: "widgetBuilderEncode.measureAField", defaultValue: "Measure a Field"),
                            builder: builder
                        ) {
                            builder.addMeasure($0)
                        }
                    }
                }
                ForEach(Array(measures.enumerated()), id: \.offset) { index, measure in
                    MeasureRow(index: index, measure: measure, builder: builder)
                }
                if allowsMany, !measures.isEmpty {
                    FieldMenu(
                        title: String(localized: "widgetBuilderEncode.addValue", defaultValue: "Add Value"),
                        builder: builder
                    ) { builder.addMeasure($0) }
                }
            }
        }
    }
}

private struct MeasureRow: View {
    let index: Int
    let measure: ChartMeasure
    let builder: WidgetBuilderModel

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Menu {
                OptionPicker(
                    title: String(localized: "widgetBuilderEncode.aggregate", defaultValue: "Aggregate"),
                    selection: Binding(
                        get: { measure.aggregate },
                        set: { value in builder.updateMeasure(at: index) { $0.aggregate = value } }),
                    options: builder.aggregates(for: measure.field), label: \.title)
            } label: {
                Text(measure.aggregate.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(String(localized: "widgetBuilderEncode.howTheValuesAre", defaultValue: "How the values are combined"))
            if measure.aggregate.needsField || measure.field != nil {
                if let field = measure.field {
                    Text(field).font(Typography.data()).lineLimit(1).truncationMode(.middle)
                } else {
                    FieldMenu(title: String(localized: "common.field", defaultValue: "Field"), builder: builder) {
                        path in
                        builder.updateMeasure(at: index) { $0.field = path }
                    }
                }
            } else {
                Text(String(localized: "widgetBuilderEncode.documents", defaultValue: "documents")).foregroundStyle(
                    .secondary)
            }
            Spacer(minLength: Spacing.xs)
            Button(
                String(localized: "widgetBuilderEncode.remove", defaultValue: "Remove"),
                systemImage: "xmark.circle.fill"
            ) { builder.removeMeasure(at: index) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(String(localized: "widgetBuilderEncode.removeThisValue", defaultValue: "Remove this value"))
        }
    }
}

/// A raw field (scatter axes, table columns): values as they are, one row per document.
private struct RawFieldWell: View {
    let title: String
    let index: Int
    let builder: WidgetBuilderModel
    var optional = false

    var body: some View {
        let fields = builder.draft.chart.fields
        Well(
            title: title, name: "field\(index)", optional: optional,
            onDrop: FieldDrop { builder.setRawField($0, at: index) }
        ) {
            // A scatter plot's empty x slot keeps y in place.
            if fields.indices.contains(index), !fields[index].isEmpty {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: builder.kind(of: fields[index]).symbol).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(fields[index]).font(Typography.data()).lineLimit(1)
                    Spacer()
                    Button(
                        String(localized: "widgetBuilderEncode.remove", defaultValue: "Remove"),
                        systemImage: "xmark.circle.fill"
                    ) {
                        builder.setRawField(nil, at: index)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(String(localized: "widgetBuilderEncode.removeField", defaultValue: "Remove \(fields[index])"))
                }
            } else {
                FieldMenu(
                    title: String(localized: "widgetBuilderEncode.addField", defaultValue: "Add Field"),
                    builder: builder
                ) {
                    builder.setRawField($0, at: index)
                }
            }
        }
    }
}

// MARK: - Filter

private struct FilterSection: View {
    let builder: WidgetBuilderModel

    var body: some View {
        Text(
            String(
                localized: "widgetBuilderEncode.onlyDocumentsMatchingEvery",
                defaultValue: "Only documents matching every filter are used.")
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        // Identified by filter, not position: a card's typed text stays with it when another card is removed.
        ForEach(builder.filterCards) { card in
            FilterCard(index: card.index, filter: card.filter, builder: builder)
        }
        FieldMenu(
            title: String(localized: "widgetBuilderEncode.addFilter", defaultValue: "Add Filter"), builder: builder
        ) { builder.addFilter($0) }
        .accessibilityIdentifier(AXID.Dashboard.Editor.addFilter)
    }
}

/// One filter, with controls for its field's type (like Atlas's filter cards).
struct FilterCard: View {
    let index: Int
    let filter: ChartFilter
    let builder: WidgetBuilderModel
    @State private var newValue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: builder.kind(of: filter.field).symbol).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(filter.field).font(Typography.data().weight(.semibold)).lineLimit(1)
                Spacer()
                conditionMenu
                Button(
                    String(localized: "widgetBuilderEncode.remove", defaultValue: "Remove"),
                    systemImage: "xmark.circle.fill"
                ) {
                    builder.removeFilter(at: index)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(String(localized: "widgetBuilderEncode.removeThisFilter", defaultValue: "Remove this filter"))
            }
            editor
        }
        .padding(Spacing.s)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: Radius.field))
        .overlay(RoundedRectangle(cornerRadius: Radius.field).strokeBorder(Color(nsColor: .separatorColor)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(filter.field)
        .accessibilityIdentifier(AXID.Dashboard.Editor.filter(index))
    }

    private var kind: FieldKind { builder.kind(of: filter.field) }

    /// A value as people read it: strings without their quotes (the tooltip shows the exact literal).
    static func display(_ literal: String) -> String {
        if case .string(let text)? = try? ShellParser().parseValue(literal) { return DisplayFormatter.sanitized(text) }
        return literal
    }

    /// The conditions that suit this field's type.
    private var conditionMenu: some View {
        Menu {
            ConditionOptions(kind: kind) { set($0) }
        } label: {
            Text(filter.condition.title)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func set(_ condition: ChartFilter.Condition) { builder.updateFilter(at: index, condition) }

    /// Changes the filter's list of values as the model has it now. Actions never use the values this card drew
    /// with: a text field keeps the submit action of its first render, which would drop values ticked since.
    private func changeValues(_ change: ([String]) -> [String]) {
        guard builder.draft.chart.filters.indices.contains(index) else { return }
        switch builder.draft.chart.filters[index].condition {
        case .oneOf(let values): set(.oneOf(change(values)))
        case .noneOf(let values): set(.noneOf(change(values)))
        default: break
        }
    }

    @ViewBuilder private var editor: some View {
        switch filter.condition {
        case .oneOf(let values), .noneOf(let values):
            let offered = builder.filterValues(for: filter.field)
            let all = offered + values.filter { !offered.contains($0) }
            ForEach(all, id: \.self) { value in
                Toggle(
                    isOn: Binding(
                        get: { values.contains(value) },
                        set: { on in
                            changeValues { current in
                                on ? current + (current.contains(value) ? [] : [value]) : current.filter { $0 != value }
                            }
                        })
                ) {
                    Text(Self.display(value)).font(Typography.data()).lineLimit(1).help(value)
                }
            }
            TextField(
                String(localized: "widgetBuilderEncode.addValue", defaultValue: "Add Value"), text: $newValue,
                prompt: Text(String(localized: "widgetBuilderEncode.anotherValue", defaultValue: "Another value"))
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit {
                let value = newValue.trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { return }
                newValue = ""
                changeValues { current in current.contains(value) ? current : current + [value] }
            }
            .accessibilityIdentifier(AXID.Dashboard.Editor.addValue)
        case .between(let min, let max):
            if kind == .date {
                DateRange(min: min, max: max) { set(.between(min: $0, max: $1)) }
            } else {
                HStack {
                    TextField(
                        String(localized: "widgetBuilderEncode.from", defaultValue: "From"),
                        text: Binding(get: { min ?? "" }, set: { set(.between(min: $0, max: max)) }),
                        prompt: Text(String(localized: "widgetBuilderEncode.min", defaultValue: "Min")))
                    TextField(
                        String(localized: "widgetBuilderEncode.to", defaultValue: "To"),
                        text: Binding(get: { max ?? "" }, set: { set(.between(min: min, max: $0)) }),
                        prompt: Text(String(localized: "widgetBuilderEncode.max", defaultValue: "Max")))
                }
                .textFieldStyle(.roundedBorder)
                .font(Typography.data())
            }
        case .last(let amount, let period):
            HStack {
                Stepper(
                    value: Binding(get: { amount }, set: { set(.last(Swift.max($0, 1), period)) }),
                    in: 1...ChartFilter.maxAmount
                ) {
                    Text(amount.formatted()).monospacedDigit()
                }
                Picker(
                    String(localized: "widgetBuilderEncode.unit", defaultValue: "Unit"),
                    selection: Binding(get: { period }, set: { set(.last(amount, $0)) })
                ) {
                    ForEach(DatePeriod.allCases, id: \.self) { Text($0.plural).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        case .exists:
            EmptyView()
        case .contains(let text):
            TextField(
                String(localized: "widgetBuilderEncode.text", defaultValue: "Text"),
                text: Binding(get: { text }, set: { set(.contains($0)) }),
                prompt: Text(String(localized: "widgetBuilderEncode.anyCase", defaultValue: "Any case"))
            )
            .textFieldStyle(.roundedBorder)
        }
    }
}

/// The conditions that suit a field's type, as menu items.
struct ConditionOptions: View {
    let kind: FieldKind
    let choose: (ChartFilter.Condition) -> Void

    var body: some View {
        ForEach(Self.conditions(for: kind), id: \.self) { condition in
            Button(condition.title) { choose(condition) }
        }
    }

    static func conditions(for kind: FieldKind) -> [ChartFilter.Condition] {
        let typed: [ChartFilter.Condition] =
            switch kind {
            case .string, .objectId: [.oneOf([]), .noneOf([]), .contains("")]
            case .number: [.between(min: nil, max: nil), .oneOf([])]
            case .date: [.last(30, .day), .between(min: nil, max: nil)]
            case .bool: [.oneOf([])]
            default: []
            }
        return typed + [.exists(true), .exists(false)]
    }
}

/// Two date pickers for a date range; the filter keeps them as `ISODate("…")` literals.
struct DateRange: View {
    let min: String?
    let max: String?
    let set: (String?, String?) -> Void

    var body: some View {
        VStack(alignment: .leading) {
            bound(String(localized: "widgetBuilderEncode.from", defaultValue: "From"), min) { set($0, max) }
            bound(String(localized: "widgetBuilderEncode.to", defaultValue: "To"), max) { set(min, $0) }
        }
    }

    private func bound(_ label: String, _ literal: String?, change: @escaping (String?) -> Void) -> some View {
        HStack {
            Toggle(label, isOn: Binding(get: { literal != nil }, set: { change($0 ? Self.literal(Date()) : nil) }))
            if let literal {
                DatePicker(
                    label, selection: Binding(get: { Self.date(literal) ?? Date() }, set: { change(Self.literal($0)) }),
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
            }
        }
    }

    static func literal(_ date: Date) -> String {
        "ISODate(\"\(ShellSyntax.isoString(Int64((date.timeIntervalSince1970 * 1_000).rounded())))\")"
    }

    static func date(_ literal: String) -> Date? {
        guard case .date(let milliseconds)? = try? ShellParser().parseValue(literal) else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }
}

// MARK: - Options

private struct OptionsSection: View {
    @Bindable var builder: WidgetBuilderModel

    var body: some View {
        let chart = builder.draft.chart
        Form {
            if builder.type != .number {
                Picker(
                    String(localized: "widgetBuilderEncode.sortBy", defaultValue: "Sort By"),
                    selection: $builder.draft.chart.sort
                ) {
                    ForEach(ChartSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier(AXID.Dashboard.Editor.sort)
                Toggle(
                    String(localized: "widgetBuilderEncode.showOnlyTheTop", defaultValue: "Show Only the Top"),
                    isOn: Binding(
                        get: { chart.limit != nil },
                        set: { builder.draft.chart.limit = $0 ? 10 : nil })
                )
                .accessibilityIdentifier(AXID.Dashboard.Editor.topN)
                if let limit = chart.limit {
                    Stepper(
                        value: Binding(get: { limit }, set: { builder.draft.chart.limit = Swift.max($0, 1) }),
                        in: 1...1_000
                    ) {
                        Text(
                            builder.type.groups
                                ? String(
                                    localized: "widgetBuilderEncode.topCategories", defaultValue: "\(limit) categories")
                                : String(localized: "widgetBuilderEncode.topRows", defaultValue: "\(limit) rows")
                        )
                        .monospacedDigit()
                    }
                    if builder.type.groups {
                        Toggle(
                            String(
                                localized: "widgetBuilderEncode.groupTheRestAs",
                                defaultValue: "Group the Rest as “Other”"), isOn: $builder.draft.chart.showsOthers
                        )
                        .accessibilityIdentifier(AXID.Dashboard.Editor.others)
                    }
                }
                Picker(
                    String(localized: "widgetBuilderEncode.documentsRead", defaultValue: "Documents Read"),
                    selection: $builder.draft.limit
                ) {
                    ForEach(WidgetDraft.limits, id: \.self) { Text($0.formatted()).tag($0) }
                }
                .help(
                    String(
                        localized:
                            "widgetBuilderEncode.theMostRowsThe",
                        defaultValue:
                            "The most rows the widget reads (grouped rows, or documents for tables and scatter plots)")
                )
                .accessibilityIdentifier(AXID.Dashboard.Editor.limit)
            }
            if builder.type == .number {
                TextField(
                    String(localized: "widgetBuilderEncode.unit", defaultValue: "Unit"), text: $builder.draft.unit,
                    prompt: Text(String(localized: "widgetBuilderEncode.none", defaultValue: "None"))
                )
                .accessibilityIdentifier(AXID.Dashboard.Editor.unit)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Titles

extension ChartBinning {
    var title: String {
        switch self {
        case .none: String(localized: "widgetBuilderEncode.eachValue", defaultValue: "Each Value")
        case .period(let period): String(localized: "widgetBuilderEncode.by", defaultValue: "By \(period.title)")
        case .cyclic(.monthOfYear): String(localized: "widgetBuilderEncode.monthOfYear", defaultValue: "Month of Year")
        case .cyclic(.dayOfWeek): String(localized: "widgetBuilderEncode.dayOfWeek", defaultValue: "Day of Week")
        case .cyclic(.hourOfDay): String(localized: "widgetBuilderEncode.hourOfDay", defaultValue: "Hour of Day")
        case .number(let size):
            String(localized: "widgetBuilderEncode.binsOf", defaultValue: "Bins of \(size.formatted())")
        }
    }
}

extension DatePeriod {
    var title: String {
        switch self {
        case .year: String(localized: "widgetBuilderEncode.year", defaultValue: "Year")
        case .quarter: String(localized: "widgetBuilderEncode.quarter", defaultValue: "Quarter")
        case .month: String(localized: "widgetBuilderEncode.month", defaultValue: "Month")
        case .week: String(localized: "widgetBuilderEncode.week", defaultValue: "Week")
        case .day: String(localized: "widgetBuilderEncode.day", defaultValue: "Day")
        case .hour: String(localized: "widgetBuilderEncode.hour", defaultValue: "Hour")
        }
    }

    var plural: String {
        switch self {
        case .year: String(localized: "widgetBuilderEncode.years", defaultValue: "Years")
        case .quarter: String(localized: "widgetBuilderEncode.quarters", defaultValue: "Quarters")
        case .month: String(localized: "widgetBuilderEncode.months", defaultValue: "Months")
        case .week: String(localized: "widgetBuilderEncode.weeks", defaultValue: "Weeks")
        case .day: String(localized: "widgetBuilderEncode.days", defaultValue: "Days")
        case .hour: String(localized: "widgetBuilderEncode.hours", defaultValue: "Hours")
        }
    }
}

extension ArrayReduction {
    /// What the builder offers for arrays.
    static let choices: [ArrayReduction] = [.unwind, .length, .element(0), .element(-1)]

    var title: String {
        switch self {
        case .none: String(localized: "widgetBuilderEncode.asIs", defaultValue: "As Is")
        case .unwind: String(localized: "widgetBuilderEncode.eachElement", defaultValue: "Each Element")
        case .length: String(localized: "widgetBuilderEncode.length", defaultValue: "Length")
        case .element(0): String(localized: "widgetBuilderEncode.firstElement", defaultValue: "First Element")
        case .element(-1): String(localized: "widgetBuilderEncode.lastElement", defaultValue: "Last Element")
        case .element(let index): String(localized: "widgetBuilderEncode.element", defaultValue: "Element \(index)")
        }
    }
}

extension ChartMeasure.Aggregate {
    var title: String {
        switch self {
        case .count: String(localized: "widgetBuilderEncode.count", defaultValue: "Count")
        case .countDistinct: String(localized: "widgetBuilderEncode.distinct", defaultValue: "Distinct")
        case .sum: String(localized: "widgetBuilderEncode.sum", defaultValue: "Sum")
        case .mean: String(localized: "widgetBuilderEncode.average", defaultValue: "Average")
        case .min: String(localized: "widgetBuilderEncode.min", defaultValue: "Min")
        case .max: String(localized: "widgetBuilderEncode.max", defaultValue: "Max")
        }
    }
}

extension ChartSort {
    var title: String {
        switch self {
        case .categoryAscending: String(localized: "widgetBuilderEncode.categoryAToZ", defaultValue: "Category, A to Z")
        case .categoryDescending:
            String(localized: "widgetBuilderEncode.categoryZToA", defaultValue: "Category, Z to A")
        case .valueAscending:
            String(localized: "widgetBuilderEncode.valueLowestFirst", defaultValue: "Value, Lowest First")
        case .valueDescending:
            String(localized: "widgetBuilderEncode.valueHighestFirst", defaultValue: "Value, Highest First")
        }
    }
}

extension ChartFilter.Condition {
    var title: String {
        switch self {
        case .oneOf: String(localized: "widgetBuilderEncode.isAnyOf", defaultValue: "Is Any Of")
        case .noneOf: String(localized: "widgetBuilderEncode.isNoneOf", defaultValue: "Is None Of")
        case .between: String(localized: "widgetBuilderEncode.between", defaultValue: "Between")
        case .last: String(localized: "widgetBuilderEncode.inTheLast", defaultValue: "In the Last")
        case .exists(true): String(localized: "widgetBuilderEncode.exists", defaultValue: "Exists")
        case .exists(false): String(localized: "widgetBuilderEncode.doesntExist", defaultValue: "Doesn't Exist")
        case .contains: String(localized: "widgetBuilderEncode.contains", defaultValue: "Contains")
        }
    }
}
