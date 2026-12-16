import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Indexes (IDX-01, IDX-02)

struct IndexesView: View {
    @Bindable var model: IndexesModel
    @State private var selection: IndexInfo.ID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(summary).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "common.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise") {
                    Task { await model.refresh() }
                }
                .labelStyle(.iconOnly)
                .help(String(localized: "analysis.reloadIndexes", defaultValue: "Reload indexes"))
                Button(
                    String(localized: "analysis.createIndexEllipsis", defaultValue: "Create Index…"),
                    systemImage: "plus"
                ) {
                    model.beginCreate()
                }
                .accessibilityIdentifier(AXID.Indexes.create)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
            Divider()
            content
        }
        .task { await model.loadIfNeeded() }
        // Closing the form also cancels a confirmation it asked for (`IndexesModel.draft`).
        .sheet(item: draftBinding) { _ in IndexCreateSheet(model: model) }
        // While the form is open it asks for confirmation itself, on top of it: a second sheet here would only appear
        // after the form closed, and confirming it then would create the index the user cancelled.
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending, onConfirm: { typed in Task { await model.gate.confirm(pending.id, typed: typed) } },
                onCancel: { model.gate.cancel() })
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Drop and hide problems; the form shows its own.
            if let problem = model.gate.problem, model.draft == nil {
                ProblemBanner(problem: problem) { model.gate.problem = nil }
            }
        }
        .accessibilityContainer(AXID.Indexes.view, label: String(localized: "common.indexes", defaultValue: "Indexes"))
    }

    /// The write this view asks to confirm: none while the Create Index form is open, which asks on top of itself.
    static func pendingWrite(of model: IndexesModel) -> PendingWrite? {
        model.draft == nil ? model.gate.pending : nil
    }

    private var summary: String {
        guard let indexes = model.indexes.value else { return "" }
        let total = indexes.compactMap(\.sizeBytes).reduce(0, +)
        return String(
            AttributedString(localized: "analysis.indexes", defaultValue: "^[\(indexes.count) index](inflect: true)")
                .characters) + " · "
            + IndexesModel.sizeText(total)
    }

    private struct DraftToken: Identifiable { let id = 0 }
    private var draftBinding: Binding<DraftToken?> {
        Binding(get: { model.draft == nil ? nil : DraftToken() }, set: { if $0 == nil { model.cancelCreate() } })
    }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { Self.pendingWrite(of: model) }, set: { if $0 == nil { model.gate.cancel() } })
    }

    @ViewBuilder private var content: some View {
        switch model.indexes {
        case .failed(let problem):
            ContentUnavailableView {
                Label(problem.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            } actions: {
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                    Task { await model.refresh() }
                }
            }
        case .idle,
            .loading where model.indexes.value == nil:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            Table(model.sortedIndexes, selection: $selection) {
                TableColumn(String(localized: "common.name", defaultValue: "Name")) { index in
                    Text(index.name).font(Typography.data()).foregroundStyle(index.isHidden ? .secondary : .primary)
                }
                TableColumn(String(localized: "analysis.keys", defaultValue: "Keys")) { index in
                    Text(ShellSyntax.render(index.keys, style: .compact)).font(Typography.data())
                }
                TableColumn(String(localized: "analysis.properties", defaultValue: "Properties")) { index in
                    Text(IndexesModel.flags(index).joined(separator: ", ")).foregroundStyle(.secondary)
                }
                TableColumn(String(localized: "analysis.size", defaultValue: "Size")) { index in
                    Text(IndexesModel.sizeText(index.sizeBytes)).monospacedDigit()
                }
                .width(min: 60, ideal: 80)
                TableColumn(String(localized: "analysis.usage", defaultValue: "Usage")) { index in
                    Text(IndexesModel.usageText(index)).foregroundStyle(.secondary)
                }
            }
            .contextMenu(forSelectionType: IndexInfo.ID.self) { ids in indexMenu(for: ids) }
            .accessibilityIdentifier(AXID.Indexes.table)
        }
    }

    /// Hide/Unhide and Drop for the right-clicked index (not offered for `_id_`).
    @ViewBuilder func indexMenu(for ids: Set<IndexInfo.ID>) -> some View {
        if let id = ids.first, let index = model.sortedIndexes.first(where: { $0.id == id }), model.canModify(index) {
            Button(
                index.isHidden
                    ? String(localized: "analysis.unhideIndex", defaultValue: "Unhide Index")
                    : String(localized: "analysis.hideIndex", defaultValue: "Hide Index")
            ) {
                Task { await model.setHidden(!index.isHidden, for: index) }
            }
            Divider()
            Button(String(localized: "analysis.dropIndex", defaultValue: "Drop Index…"), role: .destructive) {
                Task { await model.drop(index) }
            }
        }
    }
}

/// The Create Index form (IDX-02), editable as a form or as JSON.
struct IndexCreateSheet: View {
    @Bindable var model: IndexesModel

    /// A TTL in words ("1 day, 2 hours"), so a slip in the seconds shows before the index is created.
    static func ttlText(_ seconds: Int64) -> String {
        Duration.seconds(seconds).formatted(
            .units(allowed: [.days, .hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Text(String(localized: "analysis.createIndexTitle", defaultValue: "Create Index")).font(
                    .title3.weight(.semibold))
                Spacer()
                Picker(String(localized: "analysis.mode", defaultValue: "Mode"), selection: jsonMode) {
                    Text(String(localized: "analysis.form", defaultValue: "Form")).tag(false)
                    Text(String(localized: "common.json", defaultValue: "JSON")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(AXID.Indexes.mode)
            }
            // Non-optional bindings: `Binding($model.draft)` force-unwraps, and the draft becomes nil (Create or
            // Cancel) while the sheet is still animating away, which crashed SwiftUI.
            if model.draftJSON != nil {
                // Colored like the query bar; never SwiftUI's TextEditor, which turns typed quotes and dashes into
                // typographic ones that don't parse. The field turns red with the error.
                CodeField(
                    text: jsonText, maxLines: 40, fillsHeight: true, highlight: QueryBar.highlight,
                    returnInsertsNewline: true,
                    accessibilityLabel: String(localized: "analysis.indexJSON", defaultValue: "Index as JSON"),
                    accessibilityIdentifier: AXID.Indexes.json
                )
                .frame(minHeight: 220)
                // The error has no position to underline: the whole field turns red.
                .overlay {
                    if model.draftJSONError != nil {
                        RoundedRectangle(cornerRadius: Radius.field).strokeBorder(.red)
                    }
                }
                if let error = model.draftJSONError { Text(error).foregroundStyle(.red).font(.callout) }
            } else if model.draft != nil {
                form(draft)
            }
            if !model.draftIssues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.draftIssues.enumerated()), id: \.offset) { _, issue in
                        Label(issue.message, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout)
                    }
                }
            }
            // Refused by Bison or the server (a unique index over duplicates, conflicting options): said here, where
            // the index is being made.
            if let problem = model.gate.problem { IndexWriteProblem(problem: problem) }
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel")) { model.cancelCreate() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(AXID.Indexes.cancelCreate)
                Button(String(localized: "analysis.create", defaultValue: "Create")) {
                    Task { await model.submitDraft() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.gate.isWriting)
                .accessibilityIdentifier(AXID.Indexes.confirmCreate)
            }
        }
        .padding(Spacing.windowMargin)
        .frame(width: 560)
        // The production confirmation appears on top of the form; Cancel there leaves the form open.
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending, onConfirm: { typed in Task { await model.gate.confirm(pending.id, typed: typed) } },
                onCancel: { model.gate.cancel() })
        }
        .accessibilityContainer(
            AXID.Indexes.createSheet,
            label: String(localized: "analysis.createIndexTitle", defaultValue: "Create Index"))
    }

    /// The write the form asks to confirm, while the form is open.
    static func pendingWrite(of model: IndexesModel) -> PendingWrite? {
        model.draft == nil ? nil : model.gate.pending
    }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { Self.pendingWrite(of: model) }, set: { if $0 == nil { model.gate.cancel() } })
    }

    private var jsonText: Binding<String> {
        Binding(get: { model.draftJSON ?? "" }, set: { if model.draftJSON != nil { model.draftJSON = $0 } })
    }

    private var draft: Binding<IndexDraft> {
        Binding(get: { model.draft ?? IndexDraft() }, set: { if model.draft != nil { model.draft = $0 } })
    }

    /// One key's binding, looked up by id: `ForEach($draft.keys)` bindings crash when a key is removed.
    private func key(_ id: IndexDraft.Key.ID, in draft: Binding<IndexDraft>) -> Binding<IndexDraft.Key> {
        Binding(
            get: { draft.wrappedValue.keys.first { $0.id == id } ?? IndexDraft.Key(field: "") },
            set: { value in
                guard let index = draft.wrappedValue.keys.firstIndex(where: { $0.id == id }) else { return }
                draft.wrappedValue.keys[index] = value
            })
    }

    private var jsonMode: Binding<Bool> {
        Binding(get: { model.draftJSON != nil }, set: { model.setDraftJSONMode($0) })
    }

    private func form(_ draft: Binding<IndexDraft>) -> some View {
        Form {
            Section(String(localized: "analysis.keys", defaultValue: "Keys")) {
                ForEach(draft.wrappedValue.keys.map(\.id), id: \.self) { id in
                    let key = key(id, in: draft)
                    HStack {
                        TextField(String(localized: "common.field", defaultValue: "Field"), text: key.field).font(
                            Typography.data()
                        )
                        .accessibilityIdentifier(AXID.Indexes.keyField)
                        Picker(String(localized: "analysis.kind", defaultValue: "Kind"), selection: key.kind) {
                            ForEach(IndexDraft.KeyKind.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier(AXID.Indexes.keyKind)
                        Button(
                            String(localized: "analysis.remove", defaultValue: "Remove"), systemImage: "minus.circle"
                        ) {
                            draft.wrappedValue.keys.removeAll { $0.id == id }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier(AXID.Indexes.removeKey)
                    }
                }
                Button(String(localized: "analysis.addKey", defaultValue: "Add Key"), systemImage: "plus") {
                    draft.wrappedValue.keys.append(IndexDraft.Key(field: ""))
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier(AXID.Indexes.addKey)
            }
            Section(String(localized: "common.options", defaultValue: "Options")) {
                TextField(
                    String(localized: "common.name", defaultValue: "Name"), text: draft.name,
                    prompt: Text(draft.wrappedValue.defaultName)
                )
                .font(Typography.data())
                .accessibilityIdentifier(AXID.Indexes.name)
                Toggle(String(localized: "analysis.unique", defaultValue: "Unique"), isOn: draft.isUnique)
                    .accessibilityIdentifier(AXID.Indexes.unique)
                Toggle(String(localized: "analysis.sparse", defaultValue: "Sparse"), isOn: draft.isSparse)
                    .accessibilityIdentifier(AXID.Indexes.sparse)
                Toggle(
                    String(localized: "analysis.hiddenFromTheQuery", defaultValue: "Hidden from the query planner"),
                    isOn: draft.isHidden
                )
                .accessibilityIdentifier(AXID.Indexes.hidden)
                TextField(
                    String(localized: "analysis.expireAfterSeconds", defaultValue: "Expire after (seconds)"),
                    text: draft.expireAfterSecondsText,
                    prompt: Text(String(localized: "analysis.noTtl", defaultValue: "No TTL"))
                )
                .accessibilityIdentifier(AXID.Indexes.expireAfter)
                if let ttl = draft.wrappedValue.expireAfterSeconds {
                    // The TTL in words: the server deletes documents this long after their date.
                    Text(
                        String(
                            localized: "analysis.ttlDeletesAfter",
                            defaultValue: "The server deletes each document \(Self.ttlText(ttl)) after its date.")
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                documentField(
                    String(localized: "analysis.partialFilter", defaultValue: "Partial filter"),
                    text: draft.partialFilterText,
                    placeholder: String(localized: "analysis.statusActive", defaultValue: "{ status: 'active' }"),
                    identifier: AXID.Indexes.partialFilter)
                documentField(
                    String(localized: "common.collation", defaultValue: "Collation"), text: draft.collationText,
                    placeholder: String(localized: "analysis.localeEn", defaultValue: "{ locale: 'en' }"),
                    identifier: AXID.Indexes.collation)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 360)
    }

    /// A query document typed in the form, under its label at the row's full width: colored like the query bar's
    /// fields, Tab going on to the next control.
    private func documentField(_ title: String, text: Binding<String>, placeholder: String, identifier: String)
        -> some View
    {
        VStack(alignment: .leading, spacing: Spacing.xs + Spacing.xxs) {
            Text(title)
            CodeField(
                text: text, placeholder: placeholder, maxLines: 3, highlight: QueryBar.highlight, tabMovesFocus: true,
                accessibilityLabel: title, accessibilityIdentifier: identifier)
        }
    }
}

/// Why the index wasn't created, inside the form: what happened and what to do, with the server's own words under
/// Details.
struct IndexWriteProblem: View {
    let problem: Problem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(problem.title).font(.callout.weight(.semibold))
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let details = problem.details, !details.isEmpty {
                    DisclosureGroup(String(localized: "analysis.details", defaultValue: "Details")) {
                        Text(details)
                            .font(Typography.data())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityContainer(AXID.Indexes.createProblem, label: problem.title)
    }
}

// MARK: - Explain (EXP-01)

struct ExplainSheet: View {
    /// Room for the verdict, the numbers and a plan of a few stages without scrolling; fits the minimum (940×600) window.
    static let size = CGSize(width: 760, height: 560)

    @Bindable var model: ExplainModel
    let onClose: () -> Void
    @State private var showsRaw: Bool

    /// - Parameter showsRaw: start on the raw server output instead of the summary.
    init(model: ExplainModel, showsRaw: Bool = false, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        self._showsRaw = State(initialValue: showsRaw)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Text(String(localized: "common.explain", defaultValue: "Explain")).font(.title3.weight(.semibold))
                Text(verbatim: model.namespace.description).font(Typography.data()).foregroundStyle(.secondary)
                Spacer()
                Picker(String(localized: "analysis.view", defaultValue: "View"), selection: $showsRaw) {
                    Text(String(localized: "analysis.summary", defaultValue: "Summary")).tag(false)
                    Text(String(localized: "analysis.raw", defaultValue: "Raw")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if !model.omittedWriteStages.isEmpty {
                // Explain runs the pipeline; the stages that write are left out so it never writes.
                Text(
                    String(
                        localized: "analysis.writeStagesNotExplained",
                        defaultValue:
                            "\(model.omittedWriteStages.joined(separator: ", ")) isn't explained: Explain never writes."
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Group {
                switch model.summary {
                case .loaded(let summary):
                    if showsRaw {
                        CodeTextView(
                            content: CodeTextContent(
                                revision: 1, text: model.rawJSON,
                                highlights: DocumentJSON.highlights(for: model.rawJSON)),
                            accessibilityLabel: String(
                                localized: "analysis.explainOutput", defaultValue: "Explain output"))
                    } else {
                        ScrollView {
                            ExplainCard(summary: summary).padding(.bottom, Spacing.s)
                        }
                        .scrollIndicators(.automatic)
                    }
                case .failed(let problem):
                    ContentUnavailableView {
                        Label(problem.title, systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem.message)
                    }
                default:
                    ProgressView(String(localized: "analysis.explaining", defaultValue: "Explaining…")).frame(
                        maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 280)
            HStack {
                Button(String(localized: "analysis.explainAgain", defaultValue: "Explain Again")) {
                    Task { await model.rerun() }
                }.disabled(model.isRunning)
                Spacer()
                Button(String(localized: "common.done", defaultValue: "Done"), action: onClose).keyboardShortcut(
                    .defaultAction)
            }
        }
        .padding(Spacing.windowMargin)
        .frame(width: ExplainSheet.size.width, height: ExplainSheet.size.height)
        .accessibilityContainer(AXID.Explain.sheet, label: String(localized: "common.explain", defaultValue: "Explain"))
    }
}

// MARK: - Export (IO-01)

struct ExportSheet: View {
    @Bindable var model: ExportModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(String(localized: "analysis.exportFormat", defaultValue: "Export \(model.namespace.collection)")).font(
                .title3.weight(.semibold))
            Form {
                if let query = model.currentQueryText {
                    // Which documents: the query's (shown, so a filter never applies unseen) or every one.
                    Picker(
                        String(localized: "analysis.exportDocuments", defaultValue: "Documents"),
                        selection: $model.exportsWholeCollection
                    ) {
                        Text(String(localized: "analysis.matchingTheQuery", defaultValue: "Matching the Query")).tag(
                            false)
                        Text(String(localized: "analysis.wholeCollection", defaultValue: "Whole Collection")).tag(true)
                    }
                    .accessibilityIdentifier(AXID.Export.scope)
                    if !model.exportsWholeCollection {
                        Text(verbatim: query)
                            .font(Typography.data())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                            .help(query)
                            .accessibilityIdentifier(AXID.Export.query)
                    }
                }
                Picker(String(localized: "analysis.format", defaultValue: "Format"), selection: $model.options.format) {
                    ForEach(ExportFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if model.options.format == .csv {
                    Toggle(
                        String(localized: "analysis.headerRow", defaultValue: "Header row"),
                        isOn: $model.options.csvIncludesHeader)
                    Toggle(
                        String(
                            localized: "analysis.protectAgainstSpreadsheetFormulas",
                            defaultValue: "Protect against spreadsheet formulas"),
                        isOn: $model.options.csvDefusesFormulas
                    )
                    .help(
                        String(
                            localized:
                                "analysis.textStartingWithOr",
                            defaultValue:
                                "Text starting with =, +, -, @, a tab or a carriage return gets a leading ' so Excel, Numbers and Sheets don't run it as a formula"
                        ))
                    columns
                } else {
                    Picker(
                        String(localized: "analysis.extendedJson", defaultValue: "Extended JSON"),
                        selection: $model.options.ejsonMode
                    ) {
                        ForEach(ExportEJSONMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.state.isRunning)
            status
            HStack {
                Spacer()
                if model.state.isRunning {
                    Button(String(localized: "analysis.cancelExport", defaultValue: "Cancel Export")) { model.cancel() }
                } else {
                    Button(String(localized: "analysis.close", defaultValue: "Close"), action: onClose)
                        .keyboardShortcut(.cancelAction)
                    Button(String(localized: "analysis.exportEllipsis", defaultValue: "Export…")) {
                        chooseDestination()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canStart)
                    .accessibilityIdentifier(AXID.Export.start)
                }
            }
        }
        .padding(Spacing.windowMargin)
        .frame(width: 520)
        .task { if model.options.format == .csv, model.availableColumns.value == nil { await model.loadColumns() } }
        .onChange(of: model.options.format) { _, format in
            if format == .csv, model.availableColumns.value == nil { Task { await model.loadColumns() } }
        }
        .onChange(of: model.exportsWholeCollection) {
            if model.options.format == .csv { Task { await model.loadColumns() } }
        }
        .accessibilityContainer(AXID.Export.sheet, label: String(localized: "common.export", defaultValue: "Export"))
    }

    /// The save panel's file type for each format.
    static func contentType(for format: ExportFormat) -> UTType {
        switch format {
        case .csv: .commaSeparatedText
        case .jsonArray: .json
        case .ndjson: UTType(filenameExtension: "ndjson") ?? .plainText
        }
    }

    /// The CSV columns as chips to switch on and off, in the order they were found, with the count and Select All /
    /// Deselect All for wide documents.
    private var columns: some View {
        Section {
            switch model.availableColumns {
            case .loaded(let available):
                FlowLayout {
                    ForEach(available, id: \.self) { column in
                        Toggle(
                            isOn: Binding(
                                get: { model.options.csvColumns.contains(column) },
                                set: { model.setColumn(column, included: $0) })
                        ) {
                            Text(verbatim: column).font(Typography.data()).lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.chip)
                        .help(column)
                        .accessibilityLabel(column)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // A region: a bare identifier would replace each chip's own.
                .accessibilityContainer(
                    AXID.Export.columns, label: String(localized: "common.columns", defaultValue: "Columns"))
            case .failed(let problem):
                Text(problem.title).foregroundStyle(.red)
            default:
                ProgressView().controlSize(.small)
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text(String(localized: "common.columns", defaultValue: "Columns"))
                if let available = model.availableColumns.value {
                    let shown = model.options.csvColumns.count
                    let total = available.count
                    Text(String(localized: "documents.columnsShown", defaultValue: "\(shown) of \(total) fields"))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .sectionActions {
            if let available = model.availableColumns.value {
                Button(String(localized: "analysis.selectAllColumns", defaultValue: "Select All")) {
                    model.setAllColumns(included: true)
                }
                .disabled(model.options.csvColumns.count == available.count)
                Button(String(localized: "analysis.deselectAllColumns", defaultValue: "Deselect All")) {
                    model.setAllColumns(included: false)
                }
                .disabled(model.options.csvColumns.isEmpty)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .running(let progress):
            let written = String(
                AttributedString(
                    localized: "analysis.documents",
                    defaultValue:
                        "^[\(progress.documentsWritten) document](inflect: true) · \(ByteFormat.string(progress.bytesWritten))"
                ).characters)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
                Text(written)
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            // A region: a bare identifier here would replace the progress bar's and the text's own.
            .accessibilityContainer(AXID.Export.progress, label: written)
        case .finished(let summary):
            Label(
                String(
                    AttributedString(
                        localized: "analysis.exportedDocumentsTo",
                        defaultValue:
                            "Exported ^[\(summary.documents) document](inflect: true) to \(summary.destination.lastPathComponent)"
                    ).characters),
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
            .accessibilityIdentifier(AXID.Export.done)
        case .failed(let problem):
            Label(problem.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .cancelled:
            Label(
                String(
                    localized: "analysis.exportCancelledNoFile", defaultValue: "Export cancelled; no file was written."),
                systemImage: "xmark.circle"
            )
            .foregroundStyle(.secondary)
        case .idle:
            EmptyView()
        }
    }

    /// A save panel gives the destination (and the sandbox grant); the export streams straight to it.
    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.suggestedFileName
        panel.allowedContentTypes = [Self.contentType(for: model.options.format)]
        panel.canCreateDirectories = true
        panel.begin { response in
            if response == .OK, let url = panel.url { model.start(to: url) }
        }
    }
}
