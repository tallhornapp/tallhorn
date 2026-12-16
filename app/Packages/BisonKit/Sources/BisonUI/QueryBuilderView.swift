import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SuiteEditor
import SuiteUI
import SwiftUI

/// The Query Builder (QRY-09, QRY-10): choose where to run, write a query or a whole script, see its console and
/// results; save and reopen queries (QRY-05). Opened from the top of the sidebar.
struct QueryBuilderView: View {
    @Bindable var model: QueryBuilderModel
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)
    @State private var grid: GridData = .empty
    @State private var json: CodeTextContent = .empty
    @State private var selection: IndexSet = []
    @State private var treeSelection: TreePath?
    @State private var showsSaved = false
    @State private var saving: SaveDraft?
    /// The editor's share of the height above the output.
    @State private var editorFraction: CGFloat = 0.4
    @Environment(AgentsHost.self) private var agents: AgentsHost?

    private var fontSize: DataFontSize { DataFontSize(CGFloat(dataFontPoints)) }
    static let barHeight: CGFloat = 36

    /// `initialGrid`/`initialJSON` let snapshots show results without waiting for the off-main rebuild.
    init(model: QueryBuilderModel, initialGrid: GridData = .empty, initialJSON: CodeTextContent = .empty) {
        self.model = model
        _grid = State(initialValue: initialGrid)
        _json = State(initialValue: initialJSON)
    }

    var body: some View {
        VStack(spacing: 0) {
            targetBar
            Divider()
            // Scripts need room: the editor and the output share the height, and the divider drags.
            ResizableSplit(axis: .vertical, fraction: $editorFraction, minLeading: 120, minTrailing: 160) {
                editor
            } trailing: {
                output
            }
            Divider()
            statusBar
        }
        .task { await model.reloadSavedQueries() }
        .task(id: model.target) { await model.loadTargetLists() }
        .focusedSceneValue(
            \.queryPane,
            QueryPaneCommands(
                runTitle: String(localized: "queryCommands.runQuery", defaultValue: "Run Query"),
                isRunning: model.isRunning, run: model.run, cancel: model.cancel, goToQuery: model.focusEditor,
                goToResults: model.focusResults)
        )
        .task(id: RebuildKey(revision: model.revision, mode: model.viewMode)) { await rebuild() }
        .sheet(item: $saving) { draft in
            SaveQuerySheet(draft: draft, folders: model.folders, canSaveForCollection: canSaveForCollection) { draft in
                Task {
                    if await model.save(name: draft.name, folder: draft.folder, global: draft.global) != nil {
                        saving = nil
                    }
                }
            } onCancel: {
                saving = nil
            }
        }
        .sheet(item: pendingWrite) { pending in
            ConfirmWriteSheet(
                pending: pending,
                onConfirm: { typed in Task { await model.scriptGate?.confirm(pending.id, typed: typed) } },
                onCancel: { model.scriptGate?.cancel() })
        }
        // Rename and Delete come from the saved-queries popover, which closes first (QA F-M11-2).
        .sheet(item: $model.renaming) { query in
            SaveQuerySheet(
                draft: SaveDraft(name: query.name, folder: query.folder ?? "", global: query.scope == .global),
                folders: model.folders, canSaveForCollection: false,
                title: String(localized: "queryBuilder.renameQuery", defaultValue: "Rename Query"), showsScope: false
            ) { draft in
                Task {
                    await model.rename(query.id, to: draft.name, folder: draft.folder)
                    model.renaming = nil
                }
            } onCancel: {
                model.renaming = nil
            }
        }
        .confirmationDialog(
            String(localized: "queryBuilder.deleteQueryTitle", defaultValue: "Delete “\(model.deleting?.name ?? "")”?"),
            isPresented: deletingQuery, titleVisibility: .visible, presenting: model.deleting
        ) { query in
            // `query` is captured now: dismissing the dialog clears `deleting` before a task would read it.
            Button(String(localized: "common.delete", defaultValue: "Delete"), role: .destructive) {
                Task { await model.confirmDelete(query) }
            }
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) { model.deleting = nil }
        } message: { _ in
            Text(
                String(
                    localized: "queryBuilder.deleteQueryMessage",
                    defaultValue: "It's removed from Saved Queries. This can't be undone."))
        }
        .confirmationDialog(
            String(localized: "queryBuilder.replaceUnsavedTitle", defaultValue: "Replace the query in the editor?"),
            isPresented: replacingUnsaved, titleVisibility: .visible, presenting: model.pendingOpen
        ) { query in
            // `query` is captured now: dismissing the dialog clears `pendingOpen`.
            Button(String(localized: "queryBuilder.replace", defaultValue: "Replace"), role: .destructive) {
                model.open(query)
            }
            Button(
                String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel,
                action: model.cancelPendingOpen)
        } message: { query in
            Text(
                String(
                    localized: "queryBuilder.replaceUnsavedMessage",
                    defaultValue: "The editor's changes aren't saved. Opening “\(query.name)” replaces them."))
        }
        .accessibilityContainer(
            AXID.QueryBuilder.view, label: String(localized: "common.queryBuilder", defaultValue: "Query Builder"))
    }

    private var pendingWrite: Binding<PendingWrite?> {
        Binding(get: { model.scriptGate?.pending }, set: { if $0 == nil { model.scriptGate?.cancel() } })
    }

    private var deletingQuery: Binding<Bool> {
        Binding(get: { model.deleting != nil }, set: { if !$0 { model.deleting = nil } })
    }

    private var replacingUnsaved: Binding<Bool> {
        Binding(get: { model.pendingOpen != nil }, set: { if !$0 { model.cancelPendingOpen() } })
    }

    // MARK: Target

    /// The bar always shows its buttons whole. When the window is too narrow for everything (QA 2026-11-16 B2: at
    /// 940 pt, with a saved query open, Run was squeezed to "R"), the saved query's name goes first, into its
    /// bookmark's tooltip, and then the pop-up buttons give up width and truncate their own titles.
    private var targetBar: some View {
        ViewThatFits(in: .horizontal) {
            targetBar(showsName: true, fitsPickers: true)
            targetBar(showsName: false, fitsPickers: true)
            targetBar(showsName: false, fitsPickers: false)
        }
    }

    private func targetBar(showsName: Bool, fitsPickers: Bool) -> some View {
        HStack(spacing: Spacing.s) {
            Picker(
                String(localized: "common.connection", defaultValue: "Connection"),
                selection: $model.connectionChoice
            ) {
                Text(String(localized: "queryBuilder.chooseConnection", defaultValue: "Choose Connection")).tag(
                    UUID?.none)
                ForEach(model.connections) { node in Text(node.profile.name).tag(UUID?.some(node.id)) }
            }
            .labelsHidden()
            .fixedSize(horizontal: fitsPickers, vertical: true)
            .accessibilityIdentifier(AXID.QueryBuilder.connection)
            Picker(
                String(localized: "queryBuilder.database", defaultValue: "Database"), selection: $model.databaseChoice
            ) {
                Text(String(localized: "queryBuilder.chooseDatabase", defaultValue: "Choose Database")).tag(
                    String?.none)
                ForEach(Self.choices(model.databases, including: model.databaseChoice), id: \.self) {
                    Text($0).tag(String?.some($0))
                }
            }
            .labelsHidden()
            .fixedSize(horizontal: fitsPickers, vertical: true)
            .disabled(model.target.connectionID == nil)
            .accessibilityIdentifier(AXID.QueryBuilder.database)
            Picker(
                String(localized: "queryBuilder.collection", defaultValue: "Collection"),
                selection: $model.target.collection
            ) {
                Text(String(localized: "queryBuilder.namedInQuery", defaultValue: "Named in Query")).tag(String?.none)
                ForEach(Self.choices(model.collections, including: model.target.collection), id: \.self) {
                    Text($0).tag(String?.some($0))
                }
            }
            .labelsHidden()
            .fixedSize(horizontal: fitsPickers, vertical: true)
            .disabled(model.target.database == nil)
            .help(
                String(
                    localized: "queryBuilder.orNameTheCollection",
                    defaultValue: "Or name the collection in the query: db.orders.find(…)")
            )
            .accessibilityIdentifier(AXID.QueryBuilder.collection)
            Spacer(minLength: Spacing.s)
            if let current = model.current {
                // Which saved query Save writes to (QA F-M11-1: only the Save button's tooltip said).
                let name = current.name
                let title =
                    model.hasUnsavedChanges
                    ? String(localized: "queryBuilder.currentEdited", defaultValue: "\(name) — Edited") : name
                Group {
                    if showsName {
                        Label(title, systemImage: "bookmark").labelStyle(.titleAndIcon)
                    } else {
                        Label(title, systemImage: "bookmark").labelStyle(.iconOnly)
                    }
                }
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.secondary)
                .help(
                    String(localized: "queryBuilder.currentHelp", defaultValue: "The saved query “\(name)” is open")
                )
                .accessibilityIdentifier(AXID.QueryBuilder.currentQuery)
            }
            Button(String(localized: "queryBuilder.savedQueries", defaultValue: "Saved Queries"), systemImage: "folder")
            { showsSaved.toggle() }
            .labelStyle(.iconOnly)
            .fixedSize()
            .help(String(localized: "queryBuilder.openASavedQuery", defaultValue: "Open a saved query"))
            .accessibilityIdentifier(AXID.QueryBuilder.saved)
            // Picking a query asks first (the dialog above) when it would replace text that isn't saved.
            .popover(isPresented: $showsSaved, arrowEdge: .bottom) {
                SavedQueriesList(model: model, onOpen: model.requestOpen)
            }
            saveButton
            if model.isRunning {
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), systemImage: "stop.fill") {
                    model.cancel()
                }
                .keyboardShortcut(".", modifiers: .command)
                .fixedSize()
                .help(String(localized: "queryBuilder.cancelTheQuery", defaultValue: "Cancel the query (⌘.)"))
                .accessibilityIdentifier(AXID.QueryBuilder.cancel)
            } else {
                Button(String(localized: "common.run", defaultValue: "Run"), systemImage: "play.fill") { model.run() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .prominentActionStyle()
                    .fixedSize()
                    .help(String(localized: "queryBuilder.runTheQuery", defaultValue: "Run the query (⌘↩)"))
                    .accessibilityIdentifier(AXID.QueryBuilder.run)
            }
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.small)
        .padding(.horizontal, Spacing.m)
        .frame(height: Self.barHeight)
    }

    /// The names a pop-up offers, with the chosen one among them: an agent or a saved query can set a database or
    /// collection before its list has loaded, and a selection without a tag is a SwiftUI fault.
    static func choices(_ names: [String], including chosen: String?) -> [String] {
        guard let chosen, !names.contains(chosen) else { return names }
        return [chosen] + names
    }

    @ViewBuilder private var saveButton: some View {
        if model.current != nil {
            Menu {
                Button(String(localized: "queryBuilder.saveAsNewQuery", defaultValue: "Save as New Query…")) {
                    beginSave()
                }
                Button(String(localized: "queryBuilder.newQuery", defaultValue: "New Query")) { model.newQuery() }
                    .accessibilityIdentifier(AXID.QueryBuilder.newQuery)
            } label: {
                Label(String(localized: "common.save", defaultValue: "Save"), systemImage: "square.and.arrow.down")
            } primaryAction: {
                Task { await model.saveChanges() }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!model.hasUnsavedChanges)
            .help(
                String(
                    localized: "queryBuilder.saveChangesToS",
                    defaultValue: "Save changes to “\(model.current?.name ?? "")” (⌘S)")
            )
            .accessibilityIdentifier(AXID.QueryBuilder.save)
        } else {
            Button(String(localized: "queryBuilder.save", defaultValue: "Save…"), systemImage: "square.and.arrow.down")
            { beginSave() }
            .fixedSize()
            .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .keyboardShortcut("s", modifiers: .command)
            .help(String(localized: "queryBuilder.saveTheQueryS", defaultValue: "Save the query (⌘S)"))
            .accessibilityIdentifier(AXID.QueryBuilder.save)
        }
    }

    private var canSaveForCollection: Bool {
        model.target.connectionID != nil && model.target.database != nil
    }

    private func beginSave() {
        saving = SaveDraft(name: "", folder: "", global: !canSaveForCollection)
    }

    // MARK: Editor

    private var editor: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            CodeField(
                text: $model.text, placeholder: "db.orders.find({ status: \"paid\" }).sort({ createdAt: -1 })",
                fontSize: fontSize, maxLines: 40, fillsHeight: true, highlight: QueryBar.highlight,
                error: model.error.map { (($0.offset)..<($0.offset + 1), $0.message) }, onSubmit: { model.run() },
                returnInsertsNewline: true, focusRequest: model.editorFocusRequest,
                accessibilityLabel: String(localized: "common.query", defaultValue: "Query"),
                accessibilityIdentifier: AXID.QueryBuilder.editor
            )
            .frame(maxHeight: .infinity)
            if let error = model.error {
                Label(error.message, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .accessibilityIdentifier(AXID.QueryBuilder.error)
            }
            if let problem = model.problem {
                HStack {
                    Label(problem.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(problem.message).foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "queryBuilder.dismiss", defaultValue: "Dismiss")) {
                        model.dismissProblem()
                    }.buttonStyle(.borderless)
                }
                .font(.callout)
            }
        }
        .padding(Spacing.m)
    }

    // MARK: Output

    @ViewBuilder private var output: some View {
        if model.hasOutput {
            outputTabs
        } else {
            // Nothing has run: one invitation, no tabs.
            ContentUnavailableView(
                String(localized: "queryBuilder.writeAQuery", defaultValue: "Write a Query"),
                systemImage: "text.magnifyingglass",
                description: Text(
                    String(
                        localized: "queryBuilder.writeQueryOrScript",
                        defaultValue:
                            "Choose a connection and database, write a query or a script, and press ⌘↩. The results of its last query appear here."
                    )))
        }
    }

    private var outputTabs: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                Picker(String(localized: "queryBuilder.output", defaultValue: "Output"), selection: $model.outputTab) {
                    Text(String(localized: "queryBuilder.console", defaultValue: "Console"))
                        .tag(QueryBuilderModel.OutputTab.console)
                    Text(String(localized: "queryBuilder.results", defaultValue: "Results"))
                        .tag(QueryBuilderModel.OutputTab.results)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(AXID.QueryBuilder.outputTab)
                Spacer()
                if model.outputTab == .console {
                    Button(
                        String(localized: "queryBuilder.copyConsole", defaultValue: "Copy"), systemImage: "doc.on.doc"
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.consoleText, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.console.isEmpty)
                    .help(String(localized: "queryBuilder.copyTheConsole", defaultValue: "Copy the whole console"))
                    .accessibilityIdentifier(AXID.QueryBuilder.copyConsole)
                    Button(String(localized: "queryBuilder.clearConsole", defaultValue: "Clear"), systemImage: "trash")
                    {
                        model.clearConsole()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.console.isEmpty)
                    .help(String(localized: "queryBuilder.clearTheConsole", defaultValue: "Clear the console"))
                    .accessibilityIdentifier(AXID.QueryBuilder.clearConsole)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, Spacing.m)
            .frame(height: Self.barHeight - Spacing.s)
            Divider()
            switch model.outputTab {
            case .console:
                ConsoleView(entries: model.console, fontSize: fontSize, isRunning: model.isRunning)
            case .results:
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: Results

    private struct RebuildKey: Hashable {
        var revision: Int
        var mode: DocumentsViewMode
    }

    /// The table or JSON form of a run's results.
    enum Presentation {
        case grid(GridData)
        case json(CodeTextContent)
    }

    private func rebuild() async {
        switch await Self.presentation(of: model) {
        case .grid(let built)?: grid = built
        case .json(let built)?: json = built
        case nil: break
        }
    }

    /// Builds the model's results for its view mode with `make` (off the main actor), and hands them back only if the
    /// model still shows them: a build that finishes after a newer run, or after a switch to another view, would put
    /// an older run's rows on screen.
    static func presentation(
        of model: QueryBuilderModel,
        make: (DocumentsViewMode, [BSONDocument], Int) async -> Presentation? = Self.make
    ) async -> Presentation? {
        let key = RebuildKey(revision: model.revision, mode: model.viewMode)
        let documents = model.resultDocuments
        let built = await DocumentsView.build(
            whileCurrent: RebuildKey(revision: model.revision, mode: model.viewMode) == key
        ) {
            await make(key.mode, documents, key.revision)
        }
        return built ?? nil
    }

    /// The tree decodes lazily as nodes expand, so it needs nothing built.
    static func make(_ mode: DocumentsViewMode, _ documents: [BSONDocument], revision: Int) async -> Presentation? {
        switch mode {
        case .table: .grid(await DocumentGrid.make(from: documents, revision: revision))
        case .json: .json(await DocumentJSON.make(documents, canonical: false, revision: revision))
        case .tree: nil
        }
    }

    @ViewBuilder private var results: some View {
        switch model.result {
        case .idle:
            // A script that left nothing in Results; the console has what it did.
            Color.clear
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let problem):
            ContentUnavailableView {
                Label(problem.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text([problem.message, problem.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
            } actions: {
                Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) { model.run() }
            }
        case .loaded(let value):
            if case .count(let count) = value {
                VStack(spacing: Spacing.xs) {
                    Text(count.formatted()).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                    Text(String(localized: "queryBuilder.matchingDocuments", defaultValue: "matching documents"))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(AXID.QueryBuilder.results)
            } else if model.resultDocuments.isEmpty {
                ContentUnavailableView(
                    String(localized: "queryBuilder.noResults", defaultValue: "No Results"), systemImage: "tablecells",
                    description: Text(
                        String(
                            localized: "queryBuilder.noDocumentsMatchThis",
                            defaultValue: "No documents match this query.")))
            } else {
                resultViews
            }
        }
    }

    @ViewBuilder private var resultViews: some View {
        switch model.viewMode {
        case .table:
            DataGrid(
                data: grid, dataFontSize: fontSize, selection: $selection, focusRequest: model.resultsFocusRequest
            )
            .accessibilityIdentifier(AXID.QueryBuilder.results)
        case .tree:
            let source = DocumentTreeSource(documents: model.resultDocuments, revision: model.revision)
            OutlineTree(
                source: source, dataFontSize: fontSize, initialExpansionDepth: 0, selection: $treeSelection,
                copyText: { source.copyText(at: $0) }, focusRequest: model.resultsFocusRequest
            )
            .accessibilityIdentifier(AXID.QueryBuilder.results)
        case .json:
            CodeTextView(
                content: json, dataFontSize: fontSize,
                accessibilityLabel: String(localized: "queryBuilder.resultsAsJson", defaultValue: "Results as JSON"),
                focusRequest: model.resultsFocusRequest
            )
            .accessibilityIdentifier(AXID.QueryBuilder.results)
        }
    }

    private var statusBar: some View {
        HStack(spacing: Spacing.s) {
            Text(model.status)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityIdentifier(AXID.QueryBuilder.status)
            if model.hasMore {
                Button(String(localized: "queryBuilder.showMore", defaultValue: "Show More")) {
                    Task { await model.loadMore() }
                }
                .disabled(model.isLoadingMore)
                .accessibilityIdentifier(AXID.QueryBuilder.loadMore)
            }
            Spacer()
            if model.outputTab == .results, model.hasOutput {
                Picker(String(localized: "queryBuilder.view", defaultValue: "View"), selection: $model.viewMode) {
                    ForEach(DocumentsViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if let agents {
                Divider().frame(height: 16)
                AgentsStatusButton(agents: agents)
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, Spacing.l)
        .frame(height: Self.barHeight)
    }
}

// MARK: - Saving

struct SaveDraft: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var folder: String
    var global: Bool
}

/// Name, folder and scope for a new saved query.
struct SaveQuerySheet: View {
    @State var draft: SaveDraft
    let folders: [String]
    let canSaveForCollection: Bool
    var title = String(localized: "queryBuilder.saveQuery", defaultValue: "Save Query")
    /// Off when renaming: where a saved query is available doesn't change.
    var showsScope = true
    let onSave: (SaveDraft) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(title).font(.headline)
            // A grid rather than a Form: Form's row spacing is fixed and too tight for this sheet.
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.s, verticalSpacing: Spacing.m) {
                GridRow {
                    Text(String(localized: "common.name", defaultValue: "Name"))
                        .gridColumnAlignment(.trailing)
                    TextField(String(localized: "common.name", defaultValue: "Name"), text: $draft.name)
                        .labelsHidden()
                        .accessibilityIdentifier(AXID.QueryBuilder.saveName)
                }
                GridRow {
                    Text(String(localized: "queryBuilder.folder", defaultValue: "Folder"))
                    HStack {
                        TextField(
                            String(localized: "queryBuilder.folder", defaultValue: "Folder"), text: $draft.folder,
                            prompt: Text(String(localized: "queryBuilder.none", defaultValue: "None"))
                        )
                        .labelsHidden()
                        .accessibilityIdentifier(AXID.QueryBuilder.saveFolder)
                        if !folders.isEmpty {
                            Menu(String(localized: "queryBuilder.folders", defaultValue: "Folders")) {
                                ForEach(folders, id: \.self) { folder in Button(folder) { draft.folder = folder } }
                            }
                            .labelStyle(.iconOnly)
                            .fixedSize()
                        }
                    }
                }
                if showsScope {
                    GridRow {
                        Text(String(localized: "queryBuilder.availableOn", defaultValue: "Available on"))
                        Picker(
                            String(localized: "queryBuilder.availableOn", defaultValue: "Available on"),
                            selection: $draft.global
                        ) {
                            Text(String(localized: "queryBuilder.thisCollection", defaultValue: "This collection"))
                                .tag(false)
                            Text(String(localized: "queryBuilder.anyCollection", defaultValue: "Any collection")).tag(
                                true)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        .disabled(!canSaveForCollection)
                        .accessibilityIdentifier(AXID.QueryBuilder.saveScope)
                    }
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "common.save", defaultValue: "Save")) { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier(AXID.QueryBuilder.confirmSave)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 420)
    }
}

// MARK: - Opening

/// Saved queries for the current target (and global ones), by folder, with search.
struct SavedQueriesList: View {
    @Bindable var model: QueryBuilderModel
    /// Called with the query the user picked; the builder decides whether to ask before opening it.
    let onOpen: (SavedQuery) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SearchField(
                text: $model.search, clearLabel: String(localized: "connectionEditorSheet.clear", defaultValue: "Clear")
            ) {
                TextField(
                    String(localized: "queryBuilder.search", defaultValue: "Search"), text: $model.search,
                    prompt: Text(
                        String(localized: "queryBuilder.searchSavedQueries", defaultValue: "Search saved queries"))
                )
                .accessibilityIdentifier(AXID.QueryBuilder.search)
            }
            SavedQueriesResults(model: model, onOpen: onOpen)
        }
        .padding(Spacing.m)
        .frame(width: 340)
    }
}

/// The saved queries matching the search, by folder, or an empty state when none do. Picking one closes the popover.
struct SavedQueriesResults: View {
    let model: QueryBuilderModel
    let onOpen: (SavedQuery) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if model.visibleSavedQueries.isEmpty {
            ContentUnavailableView(
                String(localized: "queryBuilder.noSavedQueries", defaultValue: "No Saved Queries"),
                systemImage: "folder",
                description: Text(
                    String(
                        localized: "queryBuilder.savedQueriesForThis",
                        defaultValue: "Saved queries for this collection and global ones appear here."))
            )
            .frame(height: 160)
        } else {
            List {
                ForEach(groups, id: \.folder) { group in
                    Section(
                        group.folder
                            ?? String(localized: "queryBuilder.savedQueries", defaultValue: "Saved Queries")
                    ) {
                        ForEach(group.queries) { query in row(query) }
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(height: 280)
            // The sidebar style's outline otherwise reads "Sidebar" (QA F-M11-3).
            .accessibilityLabel(String(localized: "queryBuilder.savedQueries", defaultValue: "Saved Queries"))
            .accessibilityIdentifier(AXID.QueryBuilder.savedList)
        }
    }

    private var groups: [(folder: String?, queries: [SavedQuery])] {
        var result: [(folder: String?, queries: [SavedQuery])] = []
        for query in model.visibleSavedQueries {
            if let last = result.indices.last, result[last].folder == query.folder {
                result[last].queries.append(query)
            } else {
                result.append((query.folder, [query]))
            }
        }
        return result
    }

    private func row(_ query: SavedQuery) -> some View {
        Button {
            onOpen(query)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(query.name).lineLimit(1)
                Text(
                    query.scope == .global
                        ? String(localized: "queryBuilder.anyCollection", defaultValue: "Any collection")
                        : String(localized: "queryBuilder.thisCollection", defaultValue: "This collection")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(query.text)
        .contextMenu {
            Button(String(localized: "queryBuilder.rename", defaultValue: "Rename…")) {
                model.renaming = query
                dismiss()
            }
            Divider()
            Button(String(localized: "queryBuilder.deleteEllipsis", defaultValue: "Delete…"), role: .destructive) {
                model.deleting = query
                dismiss()
            }
        }
        .accessibilityIdentifier(AXID.QueryBuilder.savedQuery(query.name))
    }
}
