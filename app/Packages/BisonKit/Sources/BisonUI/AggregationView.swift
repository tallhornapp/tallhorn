import BSONCore
import BisonAXID
import BisonDomain
import BisonDriver
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI

/// The aggregation builder (AGG-01…04, AGG-07): stages on the left (each with a live document count), or the whole
/// pipeline as raw text; Run executes it into the results grid on the right.
struct AggregationView: View {
    @Bindable var model: AggregationModel
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)
    @State private var allowDiskUse = false
    /// The stages pane's share of the width.
    @State private var editorFraction: CGFloat = 0.5
    @State private var grid: GridData
    /// The documents `grid` shows, row for row: copies come from these, never from newer results.
    @State private var gridDocuments: [BSONDocument]
    @State private var selection: IndexSet = []
    @Environment(AgentsHost.self) private var agents: AgentsHost?

    private var fontSize: DataFontSize { DataFontSize(CGFloat(dataFontPoints)) }

    /// - Parameter initialGrid: a prebuilt results grid of `initialDocuments` (tests/previews); normally built in a
    ///   task.
    init(model: AggregationModel, initialGrid: GridData = .empty, initialDocuments: [BSONDocument] = []) {
        self.model = model
        self._grid = State(initialValue: initialGrid)
        self._gridDocuments = State(initialValue: initialDocuments)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ResizableSplit(fraction: $editorFraction, minLeading: 300, minTrailing: 260) {
                editor.frame(maxHeight: .infinity, alignment: .top)
            } trailing: {
                VStack(spacing: 0) {
                    // Centered: empty and error states sit in the middle; the grid fills the pane anyway.
                    outputContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    statusBar
                }
            }
        }
        .task { await model.loadSchemaIfNeeded() }
        .task(id: model.resultsRevision) { await rebuildGrid() }
        .focusedSceneValue(
            \.queryPane,
            QueryPaneCommands(
                runTitle: String(localized: "queryCommands.runPipeline", defaultValue: "Run Pipeline"),
                isRunning: model.results.isLoading, run: { Task { await model.runFull(allowDiskUse: allowDiskUse) } },
                cancel: model.cancelRun, goToQuery: model.focusEditor, goToResults: model.focusResults)
        )
        .sheet(item: $model.presentedExplain) { explain in
            ExplainSheet(model: explain) { model.presentedExplain = nil }
        }
        .sheet(item: $model.presentedExport) { export in ExportSheet(model: export) { model.presentedExport = nil } }
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending, onConfirm: { typed in Task { await model.gate.confirm(pending.id, typed: typed) } },
                onCancel: { model.gate.cancel() })
        }
        .accessibilityContainer(
            AXID.Aggregation.view, label: String(localized: "aggregation.aggregation", defaultValue: "Aggregation"))
    }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { model.gate.pending }, set: { if $0 == nil { model.gate.cancel() } })
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: Spacing.m) {
            Picker(String(localized: "aggregation.mode", defaultValue: "Mode"), selection: rawBinding) {
                Text(String(localized: "aggregation.stages", defaultValue: "Stages")).tag(false)
                Text(String(localized: "aggregation.text", defaultValue: "Text")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier(AXID.Aggregation.mode)
            Menu {
                Picker(
                    String(localized: "aggregation.previewInput", defaultValue: "Preview Input"),
                    selection: $model.previewOptions.mode
                ) {
                    Text(String(localized: "aggregation.firstDocuments", defaultValue: "First Documents")).tag(
                        PipelinePreviewOptions.Mode.limit)
                    Text(String(localized: "aggregation.randomSample", defaultValue: "Random Sample")).tag(
                        PipelinePreviewOptions.Mode.sample)
                }
                Picker(
                    String(localized: "aggregation.previewSize", defaultValue: "Preview Size"),
                    selection: $model.previewOptions.sampleSize
                ) {
                    ForEach([10, 20, 50, 100], id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle(
                    String(localized: "aggregation.previewAutomatically", defaultValue: "Preview Automatically"),
                    isOn: $model.isAutoPreviewEnabled)
            } label: {
                Text(
                    String(
                        localized: "aggregation.previewDocs",
                        defaultValue: "Preview: \(model.previewOptions.sampleSize) docs"))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(
                String(
                    localized: "aggregation.stagePreviewsRunOn",
                    defaultValue: "Stage previews run on a few input documents; $out and $merge never run in previews.")
            )
            Spacer()
            Button(String(localized: "common.explain", defaultValue: "Explain"), systemImage: "stethoscope") {
                Task { await model.explainPipeline(allowDiskUse: allowDiskUse) }
            }
            .labelStyle(.iconOnly)
            .help(String(localized: "aggregation.explainThePipeline", defaultValue: "Explain the pipeline"))
            .disabled(model.compiledPipeline == nil)
            Button(String(localized: "common.export", defaultValue: "Export"), systemImage: "square.and.arrow.up") {
                model.beginExport()
            }
            .labelStyle(.iconOnly)
            .help(
                String(
                    localized: "aggregation.exportThePipelinesResults", defaultValue: "Export the pipeline's results")
            )
            .disabled(model.compiledPipeline == nil || model.writesToCollection)
            Toggle(String(localized: "aggregation.allowDiskUse", defaultValue: "Allow disk use"), isOn: $allowDiskUse)
                .toggleStyle(.checkbox)
                .help(
                    String(
                        localized: "aggregation.letStagesLikeGroup",
                        defaultValue: "Let stages like $group and $sort use temporary files for large inputs"))
            if model.results.isLoading {
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), systemImage: "xmark.circle.fill") {
                    model.cancelRun()
                }
                .keyboardShortcut(".", modifiers: .command)
            }
            Button(
                model.writesToCollection
                    ? String(localized: "aggregation.runWrite", defaultValue: "Run & Write…")
                    : String(localized: "common.run", defaultValue: "Run"),
                systemImage: "play.fill"
            ) {
                Task { await model.runFull(allowDiskUse: allowDiskUse) }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .help(String(localized: "aggregation.runTheWholePipeline", defaultValue: "Run the whole pipeline (⌘↩)"))
            // A run that writes is never replaced by another (it would be stopped partway); Cancel stops it.
            .disabled(model.isRunningWrite)
            .accessibilityIdentifier(AXID.Aggregation.run)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
    }

    private var rawBinding: Binding<Bool> {
        Binding(get: { model.isRawMode }, set: { _ = model.setRawMode($0) })
    }

    // MARK: Stages / raw text

    @ViewBuilder private var editor: some View {
        if model.isRawMode {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                CodeField(
                    text: $model.rawText, placeholder: "[ { $match: {} } ]", fontSize: fontSize, maxLines: 40,
                    fillsHeight: true, highlight: QueryBar.highlight,
                    error: model.rawError.map { ($0.range, $0.message) },
                    onSubmit: {}, focusRequest: model.editorFocusRequest,
                    accessibilityLabel: String(localized: "aggregation.pipeline", defaultValue: "Pipeline"),
                    accessibilityIdentifier: AXID.Aggregation.raw)
                if let error = model.rawError {
                    Label(error.message, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red).font(
                        .callout)
                }
            }
            .padding(Spacing.m)
        } else {
            VStack(spacing: 0) {
                // Every stage is a card; the selected one is outlined in the accent color rather than drawn on the
                // list's selection highlight, which hid the others' blocks and turned the selected one's text white.
                List {
                    ForEach(model.draft.stages) { stage in
                        StageRow(
                            model: model, stage: stage, fontSize: fontSize,
                            isSelected: model.selectedStageID == stage.id
                        )
                        // 12 pt above the first card and 8 pt below the last, as padding in the row: per-row insets
                        // on a macOS List spill into the next row's gap.
                        .padding(.top, stage.id == model.draft.stages.first?.id ? Spacing.s : 0)
                        .padding(.bottom, stage.id == model.draft.stages.last?.id ? Spacing.xs : 0)
                        // No side inset of our own: the list's 8 pt is the cards' margin.
                        .listRowInsets(EdgeInsets(top: Spacing.xs, leading: 0, bottom: Spacing.xs, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                    .onMove { model.moveStages(fromOffsets: $0, toOffset: $1) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .overlay {
                    if model.draft.stages.isEmpty {
                        ContentUnavailableView(
                            String(localized: "aggregation.noStages", defaultValue: "No Stages"),
                            systemImage: "line.3.horizontal.decrease",
                            description: Text(
                                String(
                                    localized: "aggregation.addAStageTo",
                                    defaultValue: "Add a stage to start building the pipeline.")))
                    }
                }
                Divider()
                HStack {
                    Menu(String(localized: "aggregation.addStage", defaultValue: "Add Stage"), systemImage: "plus") {
                        ForEach(StageOperator.all) { op in
                            Button(op.name) {
                                model.selectedStageID = model.addStage(op.name, after: model.selectedStageID)
                            }
                            .help(op.summary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityIdentifier(AXID.Aggregation.addStage)
                    Spacer()
                }
                .padding(.horizontal, Spacing.m)
                .frame(height: Self.barHeight)
            }
        }
    }

    // MARK: Output (Run results)

    /// Builds the results grid off the main actor. Results that changed meanwhile get their own rebuild; this one is
    /// dropped rather than showing older rows than the model holds.
    private func rebuildGrid() async {
        let revision = model.resultsRevision
        let documents = model.results.value?.documents ?? []
        let built = await DocumentsView.build(whileCurrent: model.resultsRevision == revision) {
            await DocumentGrid.make(from: documents, revision: revision)
        }
        guard let built else { return }
        grid = built
        gridDocuments = documents
    }

    /// The selected result rows in a copy format (DOC-06): exact values, never the grid's previews.
    static func copyText(_ rows: IndexSet, of documents: [BSONDocument], as format: DocumentCopyFormat) -> String {
        format.render(rows.filter { $0 < documents.count }.map { documents[$0] })
    }

    /// ⌘C on one cell: its value in shell syntax, as every grid copies it (DOC-06; QA F-M12-3: a dashboard table
    /// copied the TSV form, `'=1+1`).
    static func copyCell(_ cell: GridCellRef, of documents: [BSONDocument]) -> String {
        guard documents.indices.contains(cell.row), let value = documents[cell.row][cell.column] else { return "" }
        return DocumentsModel.copyText(value, as: .shell)
    }

    /// The results grid's context menu: the selected rows in every copy format.
    static func resultMenu(
        for rows: IndexSet, documents: [BSONDocument], pasteboard: NSPasteboard = .general
    ) -> [GridMenuItem] {
        DocumentCopyFormat.allCases.map { format in
            GridMenuItem(title: String(localized: "documents.copyAs", defaultValue: "Copy as \(format.title)")) {
                rows in
                Clipboard.copy(copyText(rows, of: documents, as: format), to: pasteboard)
            }
        }
    }

    /// The bottom bars of both panes line up.
    private static let barHeight: CGFloat = 36

    /// Passive run information at the bottom of the results pane, like the documents view's status bar.
    private var statusBar: some View {
        HStack(spacing: Spacing.s) {
            Text(outputStatus)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityIdentifier(AXID.Aggregation.status)
            Spacer()
            if let agents { AgentsStatusButton(agents: agents) }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, Spacing.m)
        .frame(height: Self.barHeight)
    }

    @ViewBuilder private var outputContent: some View {
        let state = model.results.map(\.documents)
        switch state {
        case .failed(let problem):
            ContentUnavailableView {
                Label(problem.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            }
        case .loading where grid.rows.isEmpty:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .idle:
            ContentUnavailableView(
                String(localized: "aggregation.notRunYet", defaultValue: "Not Run Yet"), systemImage: "play.circle",
                description: Text(
                    String(
                        localized: "aggregation.runThePipelineTo",
                        defaultValue: "Run the pipeline (⌘↩) to see its results.")))
        default:
            if state.value?.isEmpty == true {
                ContentUnavailableView(
                    String(localized: "aggregation.noDocuments", defaultValue: "No Documents"),
                    systemImage: "tablecells")
            } else if grid.rows.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)  // the grid is being built
            } else {
                DataGrid(
                    data: grid, dataFontSize: fontSize, selection: $selection,
                    copyText: { [gridDocuments] rows in Self.copyText(rows, of: gridDocuments, as: .shell) },
                    menuItems: { [gridDocuments] rows in Self.resultMenu(for: rows, documents: gridDocuments) },
                    copyCell: { [gridDocuments] cell in Self.copyCell(cell, of: gridDocuments) },
                    ignoresOlderRevisions: true, focusRequest: model.resultsFocusRequest
                )
                .accessibilityIdentifier(AXID.Aggregation.output)
            }
        }
    }

    private var outputStatus: String {
        Self.status(of: model.results, wasCancelled: model.wasCancelled, in: model.namespace)
    }

    /// The status line under the results.
    static func status(of results: Loadable<AggregationResult>, wasCancelled: Bool, in namespace: MongoNamespace)
        -> String
    {
        guard let result = results.value else {
            if results.isLoading { return String(localized: "aggregation.running", defaultValue: "Running…") }
            if wasCancelled { return String(localized: "aggregation.cancelled", defaultValue: "Cancelled") }
            // QA F-M8-2: a failed run read "Not run yet".
            if case .failed = results { return String(localized: "aggregation.failed", defaultValue: "Failed") }
            return String(localized: "common.notRunYet", defaultValue: "Not run yet")
        }
        // `$out`/`$merge` return nothing: what they wrote to is the news (QA F-M8-3: "0 documents").
        if !result.writeTargets.isEmpty {
            let targets = result.writeTargets.compactMap(\.namespace).map { target in
                "“" + (target.database == namespace.database ? target.collection : target.description) + "”"
            }
            let names = targets.formatted(.list(type: .and))
            return String(localized: "aggregation.wroteTo", defaultValue: "Wrote to \(names)") + " · "
                + DocumentsView.format(result.duration)
        }
        let truncated =
            result.isTruncated
            ? " · " + String(localized: "aggregation.first", defaultValue: "first \(result.documents.count)") : ""
        return String(
            AttributedString(
                localized: "aggregation.documents", defaultValue: "^[\(result.documents.count) document](inflect: true)"
            ).characters) + " · "
            + DocumentsView.format(result.duration) + truncated
    }
}

/// Two panes, side by side or stacked, with a draggable 1 pt separator. Not HSplitView/VSplitView: their divider
/// is darker than every other separator, and HSplitView reports its preferred width upward, which squeezed the
/// sidebar and overflowed the window. `leading` is the left (horizontal) or top (vertical) pane.
struct ResizableSplit<Leading: View, Trailing: View>: View {
    var axis: Axis = .horizontal
    @Binding var fraction: CGFloat
    let minLeading: CGFloat
    let minTrailing: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let total = axis == .horizontal ? proxy.size.width : proxy.size.height
            let size = Self.clamp(total * fraction, total: total, minLeading: minLeading, minTrailing: minTrailing)
            if axis == .horizontal {
                HStack(spacing: 0) {
                    leading.frame(width: size)
                    Divider().overlay { grip(size: size, total: total) }
                    trailing.frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    leading.frame(height: size)
                    Divider().overlay { grip(size: size, total: total) }
                    trailing.frame(maxHeight: .infinity)
                }
            }
        }
    }

    /// A wider, invisible grip than the 1 pt line.
    private func grip(size: CGFloat, total: CGFloat) -> some View {
        Color.clear
            .frame(width: axis == .horizontal ? Spacing.s : nil, height: axis == .vertical ? Spacing.s : nil)
            .contentShape(.rect)
            .pointerStyle(axis == .horizontal ? .columnResize : .rowResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStartWidth ?? size
                        dragStartWidth = start
                        let offset = axis == .horizontal ? drag.translation.width : drag.translation.height
                        fraction = dragged(from: start, by: offset, total: total)
                    }
                    .onEnded { _ in dragStartWidth = nil }
            )
    }

    /// The leading pane's share after dragging the separator `offset` points from a leading width of `start`.
    func dragged(from start: CGFloat, by offset: CGFloat, total: CGFloat) -> CGFloat {
        guard total > 0 else { return fraction }
        return Self.clamp(start + offset, total: total, minLeading: minLeading, minTrailing: minTrailing) / total
    }

    /// The leading width, kept between its minimum and what leaves the trailing pane its minimum.
    static func clamp(_ width: CGFloat, total: CGFloat, minLeading: CGFloat, minTrailing: CGFloat) -> CGFloat {
        min(max(width, minLeading), max(minLeading, total - minTrailing - 1))
    }
}

/// One stage: enable toggle, operator menu, body editor with errors, delete.
private struct StageRow: View {
    @AppStorage(PreferenceKey.autocomplete) private var autocomplete = true
    let model: AggregationModel
    let stage: PipelineStage
    let fontSize: DataFontSize
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Toggle(
                    String(localized: "aggregation.enabled", defaultValue: "Enabled"),
                    isOn: Binding(get: { stage.isEnabled }, set: { model.setEnabled($0, for: stage.id) })
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help(String(localized: "aggregation.includeThisStage", defaultValue: "Include this stage"))
                Menu(stage.operator) {
                    ForEach(StageOperator.all) { op in
                        Button(op.name) { model.setOperator(op.name, for: stage.id) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(Typography.data().weight(.semibold))
                Spacer()
                if let preview = model.previews[stage.id], !previewBadge(preview).isEmpty {
                    Text(previewBadge(preview))
                        .font(.caption)
                        .foregroundStyle(isFailure(preview) ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .monospacedDigit()
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, Spacing.xxs)
                        .background(.fill.tertiary, in: .capsule)
                        .help(previewHelp(preview))
                }
                Button(String(localized: "aggregation.removeStage", defaultValue: "Remove Stage"), systemImage: "trash")
                { model.removeStage(stage.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(String(localized: "aggregation.removeStage", defaultValue: "Remove Stage"))
            }
            CodeField(
                text: Binding(get: { stage.body }, set: { model.setBody($0, for: stage.id) }),
                placeholder: StageOperator.all.first { $0.name == stage.operator }?.template ?? "{ }",
                fontSize: fontSize, maxLines: 8, highlight: QueryBar.highlight,
                error: model.stageErrors[stage.id].map { ($0.range, $0.message) },
                completions: autocomplete
                    ? { text, cursor in
                        model.suggestions(forStage: stage.id, text: text, cursor: cursor).map(QueryBar.suggestion)
                    } : nil,
                onSubmit: { Task { await model.refreshPreviews() } },
                focusRequest: model.stageFocusRequests[stage.id] ?? 0,
                // Editing a stage selects it, so Add Stage goes after the one being worked on.
                onFocus: { model.selectedStageID = stage.id },
                accessibilityLabel: stage.operator, accessibilityIdentifier: AXID.Aggregation.stage(stage.operator))
            if let message = problemMessage {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .opacity(stage.isEnabled ? 1 : 0.55)
        .padding(Spacing.m)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card)
                .strokeBorder(borderColor, lineWidth: isSelected ? 2 : 1)
        }
        .contentShape(.rect(cornerRadius: Radius.card))
        .onTapGesture { model.selectedStageID = stage.id }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Selected: the accent color. Failing: red. Otherwise a hairline, so the card reads as a block in both modes.
    private var borderColor: Color {
        if isSelected { return .accentColor }
        if problemMessage != nil { return .red.opacity(0.6) }
        return Color(nsColor: .separatorColor)
    }

    /// The stage's syntax error, or the server's own words at the stage it refused (QA F-M8-1: only "error" in the
    /// badge).
    private var problemMessage: String? {
        if let error = model.stageErrors[stage.id] { return error.message }
        if let problem = model.previewProblem(for: stage.id) {
            return problem.message.isEmpty ? problem.title : problem.message
        }
        return nil
    }

    private func isFailure(_ preview: StagePreview) -> Bool {
        if case .failed = preview.result, preview.blockedByStage == nil { return true }
        return false
    }

    private func previewBadge(_ preview: StagePreview) -> String {
        switch preview.result {
        // A preview leaves the write out (AGG-03): what it loaded is this stage's input, not its result.
        case .loaded where stage.isWriteStage: String(localized: "aggregation.previewNotRun", defaultValue: "not run")
        case .loaded(let documents):
            String(
                AttributedString(
                    localized: "aggregation.docs", defaultValue: "^[\(documents.count) document](inflect: true)"
                )
                .characters)
        case .loading: String(localized: "aggregation.previewLoading", defaultValue: "…")
        case .failed where preview.blockedByStage != nil:
            String(localized: "aggregation.previewNotRun", defaultValue: "not run")
        case .failed: String(localized: "aggregation.error", defaultValue: "error")
        case .idle: ""
        }
    }

    private func previewHelp(_ preview: StagePreview) -> String {
        if case .loaded = preview.result, stage.isWriteStage {
            return String(
                localized: "aggregation.previewsDontWrite",
                defaultValue: "Previews never write. This stage runs when you run the pipeline.")
        }
        guard case .failed(let problem) = preview.result else { return "" }
        return [problem.title, problem.message].filter { !$0.isEmpty }.joined(separator: " — ")
    }
}
