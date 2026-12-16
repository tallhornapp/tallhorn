import BSONCore
import BisonAXID
import BisonDomain
import BisonDriver
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteUI
import SwiftUI

/// A collection's documents: query bar, results (table, tree or JSON) and status bar (DOC-01…09, QRY-01…03).
struct DocumentsView: View {
    @Bindable var model: DocumentsModel
    var history: QueryHistoryModel?
    /// Saves the grid's column order, widths, hidden and pinned columns under this name (DOC-01); nil doesn't.
    var columnLayoutKey: String?
    @State private var grid: GridData
    @State private var json: CodeTextContent
    @State private var treeSelection: TreePath?
    @State private var treeSources = TreeSourceCache()
    @Environment(AgentsHost.self) private var agents: AgentsHost?
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)

    /// - Parameters:
    ///   - initialGrid: a prebuilt grid (tests/previews); normally built from the page in a task.
    ///   - initialJSON: the same for the JSON view.
    init(
        model: DocumentsModel, history: QueryHistoryModel? = nil, columnLayoutKey: String? = nil,
        initialGrid: GridData = .empty, initialJSON: CodeTextContent = .empty
    ) {
        self.model = model
        self.history = history
        self.columnLayoutKey = columnLayoutKey
        self._grid = State(initialValue: initialGrid)
        self._json = State(initialValue: initialJSON)
    }

    private var fontSize: DataFontSize { DataFontSize(CGFloat(dataFontPoints)) }

    var body: some View {
        // The query bar and status bar stay whatever the results are (an empty collection too): a query filled in
        // there can always be seen and run, and the status bar keeps the agents' badge.
        VStack(spacing: 0) {
            QueryBar(model: model, history: history)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            statusBar
        }
        .task(id: ObjectIdentifier(model)) { await model.loadIfNeeded() }
        .task(id: RebuildKey(revision: model.revision, mode: model.viewMode, canonical: model.showsCanonicalJSON)) {
            await rebuild()
        }
        .sheet(item: $model.presentedExplain) { explain in ExplainSheet(model: explain) { model.presentedExplain = nil }
        }
        .sheet(item: $model.presentedExport) { export in ExportSheet(model: export) { model.presentedExport = nil } }
        // Closing the editor also cancels a confirmation it asked for (`DocumentsModel.editor`).
        .sheet(item: $model.editor) { editor in
            DocumentEditorSheet(editor: editor, onClose: { model.editor = nil }, onReplace: { model.editor = $0 })
        }
        // While the editor is open it asks for confirmations itself, on top of it: a second sheet here would only
        // appear after the editor closed.
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending, onConfirm: { typed in Task { await gate.confirm(pending.id, typed: typed) } },
                onCancel: { gate.cancel() })
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Problems from inline edits and deletes; the editor shows its own.
            if model.editor == nil, let problem = gate.problem {
                ProblemBanner(problem: problem) { gate.problem = nil }
                    .accessibilityIdentifier(AXID.Documents.writeProblem)
            }
        }
        .focusedSceneValue(\.documentsPane, model)
        .focusedSceneValue(
            \.queryPane,
            QueryPaneCommands(
                runTitle: String(localized: "queryCommands.runQuery", defaultValue: "Run Query"),
                isRunning: model.page.isLoading, run: { Task { await model.run() } }, cancel: model.cancel,
                goToQuery: model.focusFilter, goToResults: model.focusResults)
        )
        .accessibilityContainer(AXID.Documents.view, label: model.namespace.description)
    }

    private var gate: WriteGate { model.gate }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { Self.pendingWrite(of: model) }, set: { if $0 == nil { model.gate.cancel() } })
    }

    /// The write this view asks to confirm: none while the editor is open, which asks on top of itself.
    static func pendingWrite(of model: DocumentsModel) -> PendingWrite? {
        model.editor == nil ? model.gate.pending : nil
    }

    /// The grid's context menu for `rows` of `grid` (what the table shows): edit and duplicate (one row), copy formats,
    /// delete. Commands act on the rows' documents by identity, read from `grid` when the menu opens: the model may
    /// already hold a newer page than the table shows, and the page may change while the menu is open, so a row
    /// index could name another document by the time a command runs.
    static func gridMenu(
        for rows: IndexSet, of grid: GridData, model: DocumentsModel, pasteboard: NSPasteboard = .general
    ) -> [GridMenuItem] {
        let rowIDs = rows.sorted().map { rowID($0, in: grid) }
        var items: [GridMenuItem] = []
        if rows.count == 1, let row = rows.first, let rowID = rowIDs.first {
            items.append(
                GridMenuItem(
                    title: model.isView
                        ? String(localized: "documents.openDocument", defaultValue: "Open Document…")
                        : String(localized: "documents.editDocument", defaultValue: "Edit Document…")
                ) { _ in model.edit(rowID: rowID, row: row, shownRevision: grid.revision, locked: model.isView) })
            guard !model.isView else {
                items.append(.separator)
                return items + copyItems(rows, model: model, pasteboard: pasteboard)
            }
            items.append(
                GridMenuItem(
                    title: String(localized: "documents.duplicateDocument", defaultValue: "Duplicate Document…")
                ) { _ in model.duplicate(rowID: rowID) })
            items.append(.separator)
        }
        items += copyItems(rows, model: model, pasteboard: pasteboard)
        guard !model.isView else { return items }
        items.append(.separator)
        items.append(
            GridMenuItem(
                title: rows.count == 1
                    ? String(localized: "documents.deleteDocument", defaultValue: "Delete Document…")
                    : String(localized: "documents.deleteDocuments", defaultValue: "Delete \(rows.count) Documents…"),
                isDestructive: true
            ) { _ in
                Task { await model.delete(rowIDs: rowIDs) }
            })
        return items
    }

    /// The identity of the document `grid` shows at `row` (`DocumentsModel.rowID(of:)`); nil without one.
    static func rowID(_ row: Int, in grid: GridData) -> String? {
        grid.rowIDs.indices.contains(row) ? grid.rowIDs[row] : nil
    }

    private static func copyItems(_ rows: IndexSet, model: DocumentsModel, pasteboard: NSPasteboard) -> [GridMenuItem] {
        DocumentCopyFormat.allCases.map { format in
            GridMenuItem(title: String(localized: "documents.copyAs", defaultValue: "Copy as \(format.title)")) {
                rows in
                Clipboard.copy(model.copyText(for: rows, as: format), to: pasteboard)
            }
        }
    }

    /// The cell's context-menu commands (DOC-06): its value in every copy format.
    static func cellMenu(for cell: GridCellRef, model: DocumentsModel, pasteboard: NSPasteboard = .general)
        -> [GridMenuItem]
    {
        DocumentCopyFormat.allCases.map { format in
            GridMenuItem(
                title: String(localized: "documents.copyValueAs", defaultValue: "Copy Value as \(format.title)")
            ) { _ in
                Clipboard.copy(
                    model.copyText(field: cell.column, ofRow: cell.rowID, at: cell.row, as: format), to: pasteboard)
            }
        }
    }

    /// Where a nested value's chip leads in the tree (DOC-01): the document's field, found by the row's identity.
    static func drillInPath(_ cell: GridCellRef, in documents: [BSONDocument]) -> TreePath? {
        let row = cell.rowID.flatMap { id in documents.firstIndex { DocumentsModel.rowID(of: $0) == id } } ?? cell.row
        guard documents.indices.contains(row), documents[row][cell.column] != nil else { return nil }
        return DocumentTreeSource.path(row: row, field: cell.column, in: documents[row])
    }

    private func drillIn(_ cell: GridCellRef) {
        guard let path = Self.drillInPath(cell, in: model.lastPage?.documents ?? []) else { return }
        treeSelection = path
        model.viewMode = .tree
    }

    /// The page as JSON in the current mode. Its revision is new every time (the mode changes the text, not the
    /// page), while the identity is the page's, so a large page stays unfolded when switching relaxed ⇄ canonical.
    static func jsonContent(
        _ documents: [BSONDocument], canonical: Bool, page: Int, after previous: CodeTextContent
    ) async -> CodeTextContent {
        await DocumentJSON.make(documents, canonical: canonical, revision: previous.revision + 1, page: page)
    }

    private struct RebuildKey: Hashable {
        var revision: Int
        var mode: DocumentsViewMode
        var canonical: Bool
    }

    /// Builds presentation state off the main actor and hands it back only if what it was built from is still what
    /// the model shows: a build that finishes after a newer page (or mode) came in would put older rows on screen
    /// than the model holds, and actions by row index would then hit other documents.
    static func build<Value>(
        whileCurrent isCurrent: @autoclosure () -> Bool, _ make: () async -> Value
    ) async -> Value? {
        let value = await make()
        guard !Task.isCancelled, isCurrent() else { return nil }
        return value
    }

    /// Derived presentation state is built off the main actor, once per page (and per JSON mode).
    private func rebuild() async {
        let revision = model.revision
        guard let page = model.lastPage else {
            grid = .empty
            json = .empty
            return
        }
        switch model.viewMode {
        case .table:
            guard grid.revision != revision else { return }
            let built = await Self.build(whileCurrent: model.revision == revision) {
                await DocumentGrid.make(from: page.documents, revision: revision)
            }
            if let built { grid = built }
        case .json:
            let canonical = model.showsCanonicalJSON
            let previous = json
            let built = await Self.build(
                whileCurrent: model.revision == revision && model.showsCanonicalJSON == canonical
            ) {
                await Self.jsonContent(page.documents, canonical: canonical, page: revision, after: previous)
            }
            if let built { json = built }
        case .tree:
            break  // the tree decodes lazily as nodes expand
        }
    }

    @ViewBuilder private var content: some View {
        if let page = model.lastPage, !page.documents.isEmpty {
            VStack(spacing: 0) {
                // A query that failed while these results were up: they stay, and this says why.
                if let problem = model.failedQueryProblem {
                    ProblemBanner(problem: problem) { model.dismissFailedQueryProblem() }
                }
                results(page)
            }
        } else if case .failed(let problem) = model.page {
            ContentUnavailableView {
                Label(problem.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            } actions: {
                // What's in the query bar, which is what failed (a previous query's results aren't on screen).
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                    Task { await model.run() }
                }
            }
        } else if model.isAwaitingRun, case .idle = model.page {
            // Filled in by a link or an agent: it runs when the user says so (MCP-15).
            ContentUnavailableView {
                Label(String(localized: "documents.notRunYet", defaultValue: "Not Run Yet"), systemImage: "play.circle")
            } description: {
                Text(
                    String(
                        localized: "documents.runTheQueryToSee",
                        defaultValue: "Run the query (⌘↩) to see the documents it finds."))
            } actions: {
                Button(String(localized: "common.run", defaultValue: "Run")) { Task { await model.run() } }
            }
        } else if model.isEmptyCollection {
            emptyCollection
        } else if case .loaded = model.page {
            // The collection has documents (an empty one gets `emptyCollection`), but none on this page or filter.
            ContentUnavailableView {
                Label(
                    model.applied.filter.isEmpty
                        ? String(localized: "documents.noDocuments", defaultValue: "No Documents")
                        : String(localized: "documents.noMatches", defaultValue: "No Matches"),
                    systemImage: "tablecells")
            } description: {
                Text(
                    model.applied.filter.isEmpty
                        ? String(localized: "documents.nothingOnThisPage", defaultValue: "Nothing past this point.")
                        : String(
                            localized: "documents.noDocumentsMatchThis", defaultValue: "No documents match this filter."
                        ))
            } actions: {
                if !model.applied.filter.isEmpty {
                    Button(String(localized: "documents.clearFilter", defaultValue: "Clear Filter")) {
                        Task { await model.clearFilter() }
                    }
                    .accessibilityIdentifier(AXID.Documents.clearFilter)
                }
            }
            .accessibilityContainer(
                AXID.Documents.empty, label: String(localized: "documents.noDocuments", defaultValue: "No Documents"))
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func results(_ page: DocumentPage) -> some View {
        switch model.viewMode {
        case .table:
            DataGrid(
                data: grid, dataFontSize: fontSize, selection: $model.selection,
                // By the row's document, never its index: the model may already hold a newer page than the table.
                onOpen: { [grid] row in
                    model.edit(rowID: Self.rowID(row, in: grid), row: row, shownRevision: grid.revision)
                },
                copyText: { model.copyText(for: $0) },
                // A view's documents can't be changed (QA F-M5-6).
                onEditCell: model.isView
                    ? nil
                    : { [grid] edit in
                        // By the edited document's identity, never its row, and only while the model still holds
                        // the page the table showed: the page may have changed since.
                        guard let rowID = edit.rowID else { return }
                        Task {
                            await model.updateCell(
                                rowID: rowID, key: edit.column, text: edit.text, shownRevision: grid.revision)
                        }
                    },
                menuItems: { [grid] rows in Self.gridMenu(for: rows, of: grid, model: model) },
                cellMenuItems: { cell in Self.cellMenu(for: cell, model: model) },
                copyCell: { cell in model.copyText(field: cell.column, ofRow: cell.rowID, at: cell.row, as: .shell) },
                onDrillIn: { cell in drillIn(cell) }, autosaveName: columnLayoutKey, ignoresOlderRevisions: true,
                focusRequest: model.resultsFocusRequest
            )
            .accessibilityIdentifier(AXID.Documents.grid)
        case .tree:
            let source = treeSources.source(for: model, documents: page.documents)
            OutlineTree(
                source: source, dataFontSize: fontSize, initialExpansionDepth: page.documents.count == 1 ? 1 : 0,
                selection: $treeSelection, copyText: { source.copyText(at: $0) }, expandsSelection: true,
                focusRequest: model.resultsFocusRequest
            )
            .accessibilityIdentifier(AXID.Documents.tree)
        case .json:
            CodeTextView(
                content: json, dataFontSize: fontSize,
                accessibilityLabel: String(
                    localized: "documents.documentsAsJson", defaultValue: "Documents as JSON"),
                ignoresOlderRevisions: true, focusRequest: model.resultsFocusRequest
            )
            .overlay {
                // A large page takes a moment to write out: say so instead of a blank pane (QA F-M5-13).
                if json.identity != String(model.revision) {
                    DelayedProgressView(
                        String(localized: "documents.preparingJson", defaultValue: "Preparing JSON…"))
                }
            }
            .accessibilityIdentifier(AXID.Documents.json)
        }
    }

    /// A collection with no documents at all: nothing to filter or page, so just the way to add one.
    private var emptyCollection: some View {
        ContentUnavailableView {
            Label(String(localized: "documents.noDocuments", defaultValue: "No Documents"), systemImage: "tablecells")
        } description: {
            Text(String(localized: "documents.isEmpty", defaultValue: "“\(model.namespace.collection)” is empty."))
        } actions: {
            // The status bar's Insert button carries the identifier; both are on screen now.
            Button(String(localized: "documents.insertDocument", defaultValue: "Insert Document")) {
                model.insertDocument(fromTemplate: true)
            }
            .buttonStyle(.borderedProminent)
            Button(String(localized: "common.refresh", defaultValue: "Refresh")) { Task { await model.reload() } }
        }
        .accessibilityContainer(
            AXID.Documents.empty, label: String(localized: "documents.noDocuments", defaultValue: "No Documents"))
    }

    private var statusBar: some View {
        HStack(spacing: Spacing.s) {
            Text(statusText)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(statusText)
                .accessibilityIdentifier(AXID.Documents.status)
            if grid.omittedColumnCount > 0, model.viewMode == .table {
                // A partial table says so (QA F-M5-5): the first 500 fields are columns, Tree and JSON show them all.
                let shown = grid.columns.count
                let total = shown + grid.omittedColumnCount
                Text(String(localized: "documents.columnsShown", defaultValue: "\(shown) of \(total) fields"))
                    .font(.caption)
                    .padding(.horizontal, Spacing.xs)
                    .background(.quaternary, in: .capsule)
                    .help(
                        String(
                            localized: "documents.columnsShownHelp",
                            defaultValue: "The table shows the first \(shown) fields. Tree and JSON show them all.")
                    )
                    .accessibilityIdentifier(AXID.Documents.columnsTruncated)
            }
            countControl
            // Always laid out (only opacity changes) so the status bar never shifts.
            ProgressView().controlSize(.mini).opacity(model.page.isLoading ? 1 : 0)
            if let started = model.queryStartedAt {
                ElapsedLabel(since: started).accessibilityIdentifier(AXID.Documents.elapsed)
            }
            Button(
                String(localized: "documents.cancelQuery", defaultValue: "Cancel Query"),
                systemImage: "xmark.circle.fill"
            ) { model.cancel() }
            .labelStyle(.iconOnly)
            .help(String(localized: "documents.cancelQueryHelp", defaultValue: "Cancel Query (⌘.)"))
            .keyboardShortcut(".", modifiers: .command)
            .opacity(model.page.isLoading ? 1 : 0)
            .disabled(!model.page.isLoading)
            .accessibilityIdentifier(AXID.Documents.cancel)
            Spacer()
            Button(String(localized: "documents.insertDocument", defaultValue: "Insert Document"), systemImage: "plus")
            {
                model.insertDocument(fromTemplate: true)
            }
            .labelStyle(.iconOnly)
            .disabled(model.isView)
            .help(
                model.isView
                    ? String(localized: "documents.viewsCantBeChanged", defaultValue: "Views are read-only")
                    : String(localized: "documents.insertADocument", defaultValue: "Insert a Document")
            )
            .accessibilityIdentifier(AXID.Documents.insert)
            Button(String(localized: "common.explain", defaultValue: "Explain"), systemImage: "stethoscope") {
                Task { await model.explainApplied() }
            }
            .labelStyle(.iconOnly)
            .help(
                String(
                    localized: "documents.explainThisQueryHow",
                    defaultValue: "Explain this query: how the server runs it and which index it uses")
            )
            .accessibilityIdentifier(AXID.Explain.button)
            Button(String(localized: "common.export", defaultValue: "Export"), systemImage: "square.and.arrow.up") {
                model.beginExport()
            }
            .labelStyle(.iconOnly)
            .help(String(localized: "documents.exportTheResultsOf", defaultValue: "Export the results of this query"))
            .accessibilityIdentifier(AXID.Export.button)
            // Copy As works on the table's selection only. Tree and JSON leave it out, which is the room JSON's
            // Canonical checkbox needs at the minimum window width (QA 2026-11-16 B4: "Canoni-/cal").
            if model.viewMode == .table { copyMenu }
            Picker(String(localized: "documents.view", defaultValue: "View"), selection: $model.viewMode) {
                ForEach(DocumentsViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help(
                String(localized: "documents.showResultsAsA", defaultValue: "Show results as a table, a tree or JSON")
            )
            .accessibilityIdentifier(AXID.Documents.viewMode)
            if model.viewMode == .json {
                Toggle(
                    String(localized: "documents.canonical", defaultValue: "Canonical"), isOn: $model.showsCanonicalJSON
                )
                .toggleStyle(.checkbox)
                .fixedSize()
                .help(
                    String(
                        localized: "documents.showCanonicalExtendedJson",
                        defaultValue: "Show canonical Extended JSON (every type explicit)"))
            }
            pageSizeMenu
            Button(
                String(localized: "documents.previousPage", defaultValue: "Previous Page"), systemImage: "chevron.left"
            ) {
                Task { await model.previousPage() }
            }
            .labelStyle(.iconOnly)
            .help(String(localized: "documents.previousPageHelp", defaultValue: "Previous Page (⌘[)"))
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!model.canGoToPreviousPage)
            .accessibilityIdentifier(AXID.Documents.previous)
            Button(String(localized: "documents.nextPage", defaultValue: "Next Page"), systemImage: "chevron.right") {
                Task { await model.nextPage() }
            }
            .labelStyle(.iconOnly)
            .help(String(localized: "documents.nextPageHelp", defaultValue: "Next Page (⌘])"))
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!model.canGoToNextPage)
            .accessibilityIdentifier(AXID.Documents.next)
            if let agents {
                Divider().frame(height: 16)
                AgentsStatusButton(agents: agents)
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        // Clear of the window's rounded bottom corners.
        .padding(.horizontal, Spacing.l)
        .frame(height: 36)
    }

    /// DOC-05: estimated count for the whole collection, an explicit Count for filters.
    @ViewBuilder private var countControl: some View {
        if !model.applied.filter.isEmpty {
            switch model.matchCount {
            case .idle:
                Button(String(localized: "documents.count", defaultValue: "Count")) { Task { await model.count() } }
                    .help(
                        String(
                            localized: "documents.countMatchingDocumentsUp",
                            defaultValue: "Count matching documents (up to 30 s)")
                    )
                    .accessibilityIdentifier(AXID.Query.count)
            case .failed(let problem):
                // A Count that failed says why where it was asked for, not only in a tooltip (QA F-M5-9).
                Label(problem.title, systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
                    .accessibilityIdentifier(AXID.Query.countProblem)
                Button(String(localized: "documents.countAgain", defaultValue: "Count Again")) {
                    Task { await model.count() }
                }
                .accessibilityIdentifier(AXID.Query.count)
            case .loading:
                Button(String(localized: "documents.stopCounting", defaultValue: "Stop Counting")) {
                    model.cancelCount()
                }
                .accessibilityIdentifier(AXID.Query.count)
                if let started = model.countStartedAt { ElapsedLabel(since: started) }
            case .loaded(let count):
                Text(
                    String(
                        AttributedString(
                            localized: "documents.matches", defaultValue: "^[\(count) match](inflect: true)"
                        ).characters)
                )
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier(AXID.Query.count)
            }
        }
    }

    private var copyMenu: some View {
        Menu(String(localized: "documents.copyAsMenu", defaultValue: "Copy As")) {
            ForEach(DocumentCopyFormat.allCases, id: \.self) { format in
                Button(format.title) { Clipboard.copy(model.copyText(for: model.selection, as: format)) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.selection.isEmpty)
        .help(
            String(
                localized: "documents.copyTheSelectedDocuments",
                defaultValue: "Copy the selected documents as JSON, Extended JSON, shell syntax or TSV"))
    }

    private var pageSizeMenu: some View {
        Menu("\(model.pageSize)") {
            ForEach(QueryDefaults.pageSizes, id: \.self) { size in
                Button(String(localized: "documents.perPage", defaultValue: "\(size) per page")) {
                    Task { await model.setPageSize(size) }
                }
            }
            Divider()
            Button(String(localized: "documents.goToPage", defaultValue: "Go to Page…")) { model.isChoosingPage = true }
                .disabled(model.lastPage == nil)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(String(localized: "documents.documentsPerPage", defaultValue: "Documents per page"))
        .popover(isPresented: $model.isChoosingPage, arrowEdge: .top) { GoToPageView(model: model) }
        .accessibilityIdentifier(AXID.Query.pageSize)
    }

    private var statusText: String { Self.statusText(for: model) }

    /// "1–50 of ~1,200 · 18 ms · by _id", plus "Cancelled" after a cancel.
    static func statusText(for model: DocumentsModel) -> String {
        guard let page = model.lastPage else {
            if case .failed = model.page {
                return String(localized: "documents.couldntLoadDocuments", defaultValue: "Couldn't load documents")
            }
            if model.isAwaitingRun, case .idle = model.page {
                return String(localized: "common.notRunYet", defaultValue: "Not run yet")
            }
            return model.page.isLoading ? String(localized: "documents.loading", defaultValue: "Loading…") : ""
        }
        guard let range = page.range else {
            return String(localized: "documents.zeroDocuments", defaultValue: "0 documents")
        }
        let first = range.lowerBound.formatted()
        let last = range.upperBound.formatted()
        let shown =
            model.estimatedCount.map { total in
                String(
                    localized: "documents.rangeOfAboutTotal", defaultValue: "\(first)–\(last) of ~\(total.formatted())")
            } ?? "\(first)–\(last)"
        let paging = model.usesKeysetPaging ? " · " + String(localized: "documents.byId", defaultValue: "by _id") : ""
        let cancelled =
            model.wasCancelled ? " · " + String(localized: "documents.cancelled", defaultValue: "Cancelled") : ""
        return "\(shown) · \(format(page.duration))" + paging + cancelled
    }

    static func format(_ duration: Duration, locale: Locale = .current) -> String {
        ElapsedTime.format(duration, locale: locale)
    }
}
