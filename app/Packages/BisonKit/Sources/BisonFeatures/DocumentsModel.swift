import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import Observation
import SuiteCore

/// How the Documents view presents results.
nonisolated public enum DocumentsViewMode: String, CaseIterable, Sendable, Hashable {
    case table, tree, json

    public var title: String {
        switch self {
        case .table: String(localized: "documents.table", defaultValue: "Table")
        case .tree: String(localized: "documents.tree", defaultValue: "Tree")
        case .json: String(localized: "common.json", defaultValue: "JSON")
        }
    }
}

/// State and intents of a collection's Documents view: the query bar (QRY-01/02), paging (DOC-04), counts (DOC-05),
/// copy (DOC-06) and cancel (DOC-09).
///
/// Paging uses keyset ranges (`_id > last`) when the sort is `_id` alone, and skip otherwise. Only the latest
/// request may update state: a stale response from an earlier page is dropped, and a load that's cancelled or fails
/// leaves the query state that produced the visible page in place.
@Observable
public final class DocumentsModel {
    public let namespace: MongoNamespace
    public private(set) var page: Loadable<DocumentPage> = .idle
    /// Bumped on every new page, so views know when to rebuild derived state (e.g. grid cells).
    public private(set) var revision = 0
    public private(set) var estimatedCount: Int64?
    public var selection: IndexSet = []
    /// Table, tree or JSON (DOC-01…03).
    public var viewMode: DocumentsViewMode = .table
    /// The JSON view shows canonical rather than relaxed Extended JSON.
    public var showsCanonicalJSON = false
    public private(set) var pageSize: Int

    /// The query bar's text. Edits don't run anything until `run()`.
    public var draft: QueryDraft {
        didSet {
            // Filled in before anything loaded (a `tallhorn://` link, an agent's show_query): whoever did it didn't run
            // it, so the view appearing mustn't either (MCP-15).
            if case .idle = page { isAwaitingRun = true }
            // An error is about the text it was found in (QA F-M6-1: an emptied field still said "Unterminated
            // regular expression" until the next Run).
            fieldErrors.removeAll { draft[$0.field] != oldValue[$0.field] }
        }
    }
    /// The draft was filled in before anything loaded and waits for the user's Run; `loadIfNeeded` leaves it.
    public private(set) var isAwaitingRun = false
    /// Parse errors from the last `run()`, per field (QRY-02).
    public private(set) var fieldErrors: [QueryFieldError] = []
    /// The query the visible results came from.
    public private(set) var applied = CompiledQuery()
    /// Explicit count of documents matching the applied filter (DOC-05); `.idle` until asked.
    public private(set) var matchCount: Loadable<Int64> = .idle
    /// Called after a query is accepted and started (tab persistence).
    public var onRun: ((QueryDraft, CompiledQuery) -> Void)?
    /// Called when a query's run ends (query history): with its first page (duration and count), or nil when it was
    /// cancelled or failed, which history keeps too (QRY-04; QA F-M6-3: the query worth fixing went unrecorded).
    public var onRunFinished: ((QueryDraft, DocumentPage?) -> Void)?
    private var runAwaitingFirstPage: QueryDraft?

    /// The Export sheet: the status bar's button and Query ▸ Export open it (IO-01).
    public var presentedExport: ExportModel?
    /// The query bar's history list is open (the History button, Query ▸ Query History).
    public var showsHistory = false
    /// The Go to Page field is open (DOC-04).
    public var isChoosingPage = false
    /// When the query on its way started: the status bar shows the elapsed time after 2 s (QA F-M5-10).
    public private(set) var queryStartedAt: Date?
    /// When the Count on its way started.
    public private(set) var countStartedAt: Date?
    /// Raised to move keyboard focus to the filter field (Query ▸ Go to Query, Tab from the sidebar: QA F-M16-1).
    public private(set) var filterFocusRequest = 0
    /// Raised to move keyboard focus to the results (Query ▸ Go to Results).
    public private(set) var resultsFocusRequest = 0

    public func focusFilter() { filterFocusRequest += 1 }
    public func focusResults() { resultsFocusRequest += 1 }

    /// Opens the Export sheet for the applied query's results.
    public func beginExport() { presentedExport = makeExport() }

    private let client: any DatabaseClient
    private let clock: any Clock<Duration>
    /// Every write from this view goes through here (ConfirmationPolicy, CONN-17 read-only).
    public let gate: WriteGate
    /// The open document editor sheet, if any. A confirmation it asked for never outlives it: confirming after the
    /// editor closed would write what the user cancelled.
    public var editor: DocumentEditorModel? {
        didSet {
            if let oldValue, oldValue !== editor { gate.cancel() }
        }
    }
    /// The explain sheet, if shown (from the toolbar or an agent's `show_explain`).
    public var presentedExplain: ExplainModel?
    /// Server-side time limit for each query (DOC-09).
    /// The server-side limit of each request; follows Settings ▸ General (`WorkspaceModel.applyQueryDefaults`).
    public internal(set) var maxTimeMS: Int32
    public static let countTimeLimitMS: Int32 = 30_000
    private var pageIndex = 0
    /// Keyset anchors: the last `_id` of page `i - 1`, keyed by `i`.
    private var anchors: [Int: BSONValue] = [:]
    private var generation = 0
    /// Bumped per estimated-count request: only the latest may set `estimatedCount`.
    private var estimateGeneration = 0
    private var inFlight: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    /// True when the last query was cancelled by the user (the previous page, if any, stays visible).
    public private(set) var wasCancelled = false

    /// A view: its documents come from a pipeline and can't be inserted, edited or deleted (QA F-M5-6). Set again once
    /// the database's collections are listed, when the model was made before (a restored or linked collection).
    public internal(set) var isView: Bool

    public init(
        namespace: MongoNamespace, client: any DatabaseClient, pageSize: Int = 50,
        maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS, draft: QueryDraft = QueryDraft(),
        connection: ConnectionSafetyFlags = ConnectionSafetyFlags(), isView: Bool = false,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.isView = isView
        self.gate = WriteGate(connection: connection)
        self.namespace = namespace
        self.client = client
        self.pageSize = pageSize
        self.maxTimeMS = maxTimeMS
        self.draft = draft
        self.clock = clock
    }

    /// The last successfully loaded page (kept visible while the next one loads).
    public private(set) var lastPage: DocumentPage?

    /// The collection itself holds no documents: loaded, with nothing filtered, skipped or paged past. The view says
    /// so in its content area; the query bar stays, with any query filled in there.
    ///
    /// `applied` always describes `lastPage` here: a cancelled or failed load puts the previous query back.
    public var isEmptyCollection: Bool {
        guard case .loaded = page, let lastPage, lastPage.documents.isEmpty else { return false }
        return applied.filter.isEmpty && applied.skip == 0 && pageIndex == 0
    }

    public var canGoToNextPage: Bool { lastPage?.hasMore == true && !page.isLoading }
    public var canGoToPreviousPage: Bool { pageIndex > 0 && !page.isLoading }
    /// True when paging uses `_id` ranges instead of skip.
    public var usesKeysetPaging: Bool { keysetDirection != nil }

    /// Keyset paging (DOC-04) needs the sort to be `_id` alone and no collation: under a collation, `_id`s that differ
    /// only in case or accents compare equal, and `$gt` would skip the ones past a page boundary.
    private var keysetDirection: Int? { applied.collation == nil ? applied.keysetDirection : nil }

    /// A query that ran but failed while results were on screen: the results stay, and this says why the new ones
    /// didn't come. Nil otherwise (a failure with nothing on screen is the page's own state).
    public var failedQueryProblem: Problem? {
        guard lastPage != nil, case .failed(let problem) = page else { return nil }
        return problem
    }

    /// Hides `failedQueryProblem`, keeping the results on screen.
    public func dismissFailedQueryProblem() {
        guard let lastPage, case .failed = page else { return }
        page = .loaded(lastPage)
    }
    /// The draft differs from what produced the visible results.
    public var hasUnappliedChanges: Bool {
        guard case .success(let compiled) = QueryCompiler.compile(draft) else { return true }
        return compiled != applied
    }

    public func error(for field: QueryField) -> QueryFieldError? { fieldErrors.first { $0.field == field } }

    /// The error under the query bar, with where it is, so it can be found without seeing the underline (QA F-M6-1):
    /// "Filter, column 12: Invalid ObjectId", with the line too when the text has several.
    public func errorDescription(_ error: QueryFieldError) -> String {
        let text = draft[error.field]
        let (line, column) = error.position(in: text)
        let field = error.field.title
        let message = error.message
        guard text.contains(where: \.isNewline) else {
            return String(
                localized: "documents.fieldErrorAtColumn", defaultValue: "\(field), column \(column): \(message)")
        }
        return String(
            localized: "documents.fieldErrorAtLine",
            defaultValue: "\(field), line \(line), column \(column): \(message)")
    }

    // MARK: Autocomplete (QRY-03, SCH-01)

    /// The sampled schema that feeds autocomplete; nil until sampled (or when sampling failed).
    public private(set) var schema: CollectionSchema?
    private var isSamplingSchema = false

    /// Samples the collection once (`$sample`, 1,000 documents) for field-path completion.
    public func loadSchemaIfNeeded() async {
        guard schema == nil, !isSamplingSchema else { return }
        isSamplingSchema = true
        defer { isSamplingSchema = false }
        schema = try? await SchemaInference.sample(namespace, using: client)
    }

    /// Suggestions for a query-bar field at `cursor` (UTF-16).
    public func suggestions(for field: QueryField, text: String, cursor: Int) -> [CompletionItem] {
        let kind: QueryFieldKind? =
            switch field {
            case .filter: .filter
            case .projection: .projection
            case .sort: .sort
            case .collation: .collation
            case .limit, .skip: nil
            }
        guard let kind else { return [] }
        return QueryCompletion.suggestions(in: text, cursor: cursor, field: kind, schema: schema)
    }

    // MARK: Intents

    /// Runs the draft unless something is already loaded, or the draft waits for Run (`isAwaitingRun`).
    public func loadIfNeeded() async {
        guard case .idle = page, !isAwaitingRun else { return }
        await run()
    }

    /// Parses the query bar and loads the first page (⌘↩). With parse errors nothing runs and the errors are shown.
    public func run() async {
        switch QueryCompiler.compile(draft) {
        case .failure(let failure):
            fieldErrors = failure.errors
        case .success(let compiled):
            fieldErrors = []
            let committed = self.committed
            applied = compiled
            anchors = [:]
            if let size = defaultPageSize {
                pageSize = size
                defaultPageSize = nil
            }
            countTask?.cancel()
            matchCount = .idle
            onRun?(draft, compiled)
            runAwaitingFirstPage = draft
            async let estimate: Void = refreshEstimatedCount()
            await load(pageIndex: 0, restoring: committed)
            await estimate
        }
    }

    /// "Clear Filter" on the no-matches state: empties the filter (keeping sort and projection) and runs again.
    public func clearFilter() async {
        draft.filter = ""
        await run()
    }

    /// Loads a query from history into the bar and runs it (QRY-04 "re-run").
    public func run(_ entry: QueryHistoryEntry) async {
        draft = QueryDraft(
            filter: entry.filter, projection: entry.projection, sort: entry.sort, collation: entry.collation,
            limit: entry.limit, skip: entry.skip)
        await run()
    }

    /// Re-runs the applied query for the page on screen (results may have changed on the server: after a save, an
    /// inline edit or a delete). Keyset anchors are kept, so the same page comes back; one left empty steps back.
    public func reload() async {
        async let estimate: Void = refreshEstimatedCount()
        await load(pageIndex: pageIndex)
        if pageIndex > 0, case .loaded(let reloaded) = page, reloaded.documents.isEmpty {
            await load(pageIndex: pageIndex - 1)
        }
        await estimate
    }

    public func nextPage() async {
        guard canGoToNextPage, let last = lastPage else { return }
        if usesKeysetPaging, let id = last.documents.last?["_id"] { anchors[pageIndex + 1] = id }
        await load(pageIndex: pageIndex + 1)
    }

    public func previousPage() async {
        guard canGoToPreviousPage else { return }
        await load(pageIndex: pageIndex - 1)
    }

    /// The query bar holds a query the results on screen didn't come from: edited (or restored with the collection)
    /// and not run yet (QA F-M4-5). Text that doesn't parse counts too.
    public var hasUnrunChanges: Bool {
        guard lastPage != nil else { return false }
        guard case .success(let compiled) = QueryCompiler.compile(draft) else { return true }
        return compiled != applied
    }

    /// The page on screen, from 1.
    public var pageNumber: Int { pageIndex + 1 }

    /// How many pages the results have, when that's known: from the estimate (no filter) or a Count.
    public var pageCount: Int? {
        let total: Int64? = applied.filter.isEmpty ? estimatedCount : matchCount.value
        guard let total, pageSize > 0 else { return nil }
        var available = max(0, total - Int64(applied.skip))
        if let limit = applied.limit { available = min(available, Int64(limit)) }
        return max(1, Int((available + Int64(pageSize) - 1) / Int64(pageSize)))
    }

    /// Jumps to page `number` (DOC-04, QA F-M5-3): read with a skip from the start, so it's for pages nearby, not
    /// the millionth. Past the last known page does nothing.
    public func goToPage(_ number: Int) async {
        isChoosingPage = false
        guard number >= 1, number != pageNumber, !page.isLoading else { return }
        if let lastPossiblePage, number > lastPossiblePage { return }
        let previous = pageIndex
        await load(pageIndex: number - 1)
        // With no count to check against, a page past the end comes back empty: stay on the page it was asked from
        // (QA review Rm4).
        if number > 1, case .loaded(let loaded) = page, loaded.documents.isEmpty { await load(pageIndex: previous) }
    }

    /// The last page there can be: from the count when there is one, or else from the query's limit.
    public var lastPossiblePage: Int? {
        if let pageCount { return pageCount }
        guard let limit = applied.limit, limit > 0, pageSize > 0 else { return nil }
        return (limit + pageSize - 1) / pageSize
    }

    /// Stops the running query (DOC-09). The server operation is killed; the previous page stays visible.
    public func cancel() {
        inFlight?.cancel()
    }

    /// A page size Settings changed to, taken at the next Run: changing it under a page on screen would page past
    /// documents nobody saw.
    private var defaultPageSize: Int?

    /// Settings ▸ General's page size, for the next Run (QA F-M5-8).
    func applyDefaultPageSize(_ size: Int) {
        defaultPageSize = size == pageSize ? nil : size
    }

    public func setPageSize(_ size: Int) async {
        defaultPageSize = nil  // the user's own choice wins
        guard size != pageSize, size > 0 else { return }
        let committed = self.committed
        pageSize = size
        anchors = [:]
        await load(pageIndex: 0, restoring: committed)
    }

    /// Counts the documents matching the applied filter (DOC-05). Cancellable; the server stops it after 30 s.
    public func count() async {
        countTask?.cancel()
        matchCount = .loading(progress: nil)
        countStartedAt = Date()
        countGeneration += 1
        let generation = countGeneration
        let (filter, collation) = (applied.filter, applied.collation)
        let task = Task {
            let outcome: Loadable<Int64>
            do {
                let n = try await client.count(
                    filter, in: namespace, collation: collation, maxTimeMS: Self.countTimeLimitMS)
                outcome = Task.isCancelled ? .idle : .loaded(n)
            } catch is CancellationError {
                outcome = .idle
            } catch {
                outcome = .failed(Problem.unexpected(error))
            }
            // A Count replaced by a newer one says nothing over it (QA review: a cancelled one wrote "idle" over the
            // newer one's progress).
            guard countGeneration == generation else { return }
            matchCount = outcome
        }
        countTask = task
        await task.value
        if countTask == task { countStartedAt = nil }
    }

    /// Counts started, so a replaced Count's late answer is dropped.
    private var countGeneration = 0

    public func cancelCount() {
        countGeneration += 1
        countTask?.cancel()
        countTask = nil
        matchCount = .idle
        countStartedAt = nil
    }

    // MARK: Editing (EDT-01…05)

    public func document(at row: Int) -> BSONDocument? {
        guard let documents = lastPage?.documents, documents.indices.contains(row) else { return nil }
        return documents[row]
    }

    /// Opens the editor on a loaded document. A row read with a projection has only some of its fields, and saving it
    /// as it is would delete the others, so the editor then reads the whole document by `_id` first. `locked` opens it
    /// read-only until the user unlocks it (an agent's `show_document`); a view's documents always open locked.
    public func edit(row: Int, locked: Bool = false) {
        guard let document = document(at: row) else { return }
        edit(document, locked: locked)
    }

    /// Opens the editor on the document a grid row showed (DOC-01). While the table shows the page the model holds
    /// (`shownRevision` is the model's `revision`), that's the document at `row`: a view's rows may share an `_id`
    /// (`$unwind`) or have none. Otherwise it's found by its identity (`rowID(of:)`) wherever it now sits, never
    /// whatever document a reload put at that row; a view's row, which has no reliable identity, isn't opened then.
    public func edit(rowID: String?, row: Int? = nil, shownRevision: Int? = nil, locked: Bool = false) {
        if let row, shownRevision == revision, let document = document(at: row) {
            return edit(document, locked: locked)
        }
        if isView, shownRevision != nil {
            gate.problem = Self.rowsChangedProblem
            return
        }
        guard let document = loadedDocument(rowID: rowID) else { return }
        edit(document, locked: locked)
    }

    private func edit(_ document: BSONDocument, locked: Bool) {
        // A view's documents can't be changed, however the editor is opened (EDT-05).
        let locked = locked || isView
        guard rowsAreWholeDocuments else {
            guard rowsHaveStoredIDs, let id = document["_id"] else { return refuseUnidentifiedRow() }
            let loading = makeEditor(
                DocumentEditorModel(
                    namespace: namespace, loadingDocumentWithID: id, client: client, gate: gate, locked: locked,
                    timeLimitMS: maxTimeMS))
            loading.isReadOnly = isView
            editor = loading
            return
        }
        // A whole document opens even without an `_id` of its own (a view's rows, `system.profile`), read-only then:
        // nothing could find it again to save it.
        let readOnly = isView || document["_id"] == nil
        let opened = makeEditor(mode: .edit(original: document), document: document, locked: locked || readOnly)
        opened.isReadOnly = readOnly
        editor = opened
    }

    /// Whether each visible row carries its document's own `_id` (`FindQuery.returnsStoredIDs`), so the editor, inline
    /// edits and deletes reach that document. A projection that computes `_id` (`_id: "$ref"`) could name another one.
    public var rowsHaveStoredIDs: Bool { FindQuery.projectionKeepsStoredID(lastPageProjection) }

    /// The projection of the query the visible page came from.
    private var lastPageProjection: BSONDocument?

    /// The loaded document with that grid identity, or nil when the row had none or its document isn't on the page any
    /// more (a reload replaced it); the user is told which.
    private func loadedDocument(rowID: String?) -> BSONDocument? {
        guard rowsHaveStoredIDs, let rowID else {
            refuseUnidentifiedRow()
            return nil
        }
        guard let document = document(withRowID: rowID) else {
            gate.problem = Self.rowsChangedProblem
            return nil
        }
        return document
    }

    static var rowsChangedProblem: Problem {
        Problem(
            title: String(localized: "documents.rowsChanged", defaultValue: "The results changed"),
            message: String(
                localized: "documents.rowsChangedMessage",
                defaultValue: "The document you chose isn't on this page any more, so nothing was changed."),
            recoverySuggestion: String(
                localized: "documents.rowsChangedRecovery", defaultValue: "Find it in the results and try again."))
    }

    /// Whether the visible rows are whole documents: the page that's showing came from the applied query (not an
    /// earlier one, kept on screen while a run loads, failed or was cancelled), and that query has no projection.
    var rowsAreWholeDocuments: Bool {
        guard case .loaded = page, !wasCancelled else { return false }
        return applied.projection == nil
    }

    /// Views are read-only: say so before anything is sent, rather than show the server's refusal.
    private func refuseWriteToView() {
        gate.problem = Self.viewIsReadOnly(namespace.collection)
    }

    public static func viewIsReadOnly(_ name: String) -> Problem {
        Problem(
            title: String(localized: "documents.viewsAreReadOnly", defaultValue: "“\(name)” is a view"),
            message: String(
                localized: "documents.aViewShowsThe",
                defaultValue:
                    "A view shows the results of a pipeline, so its documents can't be inserted, edited or deleted."),
            recoverySuggestion: String(
                localized: "documents.changeTheCollectionIt",
                defaultValue: "Change the collection it reads from instead."))
    }

    /// The visible rows don't carry their documents' own `_id` (a projection left it out or computed it), so nothing
    /// can find, change or delete the document a row came from.
    private func refuseUnidentifiedRow() {
        guard lastPageProjection != nil else {
            gate.problem = Problem(
                title: String(localized: "documents.cantChangeThisRow", defaultValue: "Can't change this document"),
                message: String(
                    localized: "documents.theDocumentHasNoId",
                    defaultValue: "It has no _id, so Tallhorn can't find it again to change or delete it."))
            return
        }
        let omitsID: Bool =
            switch lastPageProjection?["_id"] {
            case .bool(false)?, .int32(0)?, .int64(0)?, .double(0)?: true
            default: false
            }
        gate.problem = Problem(
            title: String(localized: "documents.cantOpenThisRow", defaultValue: "Can't open this document"),
            message: omitsID
                ? String(
                    localized: "documents.theRowHasNoId",
                    defaultValue: "The projection leaves out _id, so Tallhorn can't find the whole document.")
                : String(
                    localized: "documents.theRowHasAComputedId",
                    defaultValue:
                        "The projection changes _id, so the _id shown may belong to another document and Tallhorn can't tell which document this row is."
                ),
            recoverySuggestion: omitsID
                ? String(
                    localized: "documents.includeIdInThe",
                    defaultValue: "Include _id in the projection, then try again.")
                : String(
                    localized: "documents.keepIdAsItIs",
                    defaultValue: "Include _id as it is (_id: 1) or remove the projection, then try again."))
    }

    /// Opens the editor on a new document: a blank one, or a template of the sampled schema's top-level fields.
    public func insertDocument(fromTemplate: Bool = false) {
        guard !isView else { return refuseWriteToView() }
        var template = BSONDocument()
        if fromTemplate, let schema {
            let fields = schema.fields.filter { $0.components.count == 1 && $0.path != "_id" }
            let elements: [(String, BSONValue)] = fields.map { field in
                (field.path, EditableValue.defaultValue(for: BSONEditType(templateFor: field)))
            }
            template = (try? BSONDocument(elements)) ?? BSONDocument()
        }
        editor = makeEditor(mode: .insert, document: template)
    }

    /// Opens the editor on a copy of a document without its `_id` (a new one is generated on save). A projected row is
    /// read whole first, so the copy has every field.
    public func duplicate(row: Int) {
        guard !isView else { return refuseWriteToView() }
        guard let document = document(at: row) else { return }
        duplicate(document)
    }

    /// `duplicate(row:)` of the document a grid row showed, found by its identity wherever it now sits.
    public func duplicate(rowID: String?) {
        guard !isView else { return refuseWriteToView() }
        guard let document = loadedDocument(rowID: rowID) else { return }
        duplicate(document)
    }

    private func duplicate(_ document: BSONDocument) {
        guard rowsAreWholeDocuments else {
            guard rowsHaveStoredIDs, let id = document["_id"] else { return refuseUnidentifiedRow() }
            editor = makeEditor(
                DocumentEditorModel(
                    namespace: namespace, loadingDocumentWithID: id, asCopy: true, client: client, gate: gate,
                    timeLimitMS: maxTimeMS))
            return
        }
        let copy = (try? BSONDocument(document.filter { $0.key != "_id" }.map { ($0.key, $0.value) })) ?? document
        editor = makeEditor(mode: .insert, document: copy)
    }

    private func makeEditor(
        mode: DocumentEditorModel.Mode, document: BSONDocument, locked: Bool = false
    ) -> DocumentEditorModel {
        makeEditor(
            DocumentEditorModel(
                namespace: namespace, mode: mode, document: document, client: client, gate: gate, locked: locked,
                timeLimitMS: maxTimeMS))
    }

    private func makeEditor(_ editor: DocumentEditorModel) -> DocumentEditorModel {
        // A problem from an earlier write or row belongs to that, not to the editor opening now.
        gate.problem = nil
        editor.onSaved = { [weak self] saved in
            guard let self else { return }
            // A save that finishes after its editor was closed must not close the one open now.
            if self.editor === saved { self.editor = nil }
            Task { await self.reload() }
        }
        return editor
    }

    /// Deletes the selected documents by `_id` (EDT-05); always confirmed.
    public func deleteSelected() async {
        guard !isView else { return refuseWriteToView() }
        let documents = selection.sorted().compactMap(document(at:))
        guard !documents.isEmpty else { return }
        await delete(rowIDs: documents.map(Self.rowID(of:)))
    }

    /// Deletes the documents grid rows showed (EDT-05), found by their identity wherever they now sit; always confirmed.
    /// Nothing is deleted when a row has no identity of its own (a projection left out or computed `_id`) or its
    /// document isn't on the page any more: the confirmation must count exactly the documents the user chose.
    public func delete(rowIDs: [String?]) async {
        guard !isView else { return refuseWriteToView() }
        guard !rowIDs.isEmpty else { return }
        var documents: [BSONDocument] = []
        var seen = Set<String>()
        for rowID in rowIDs {
            guard let document = loadedDocument(rowID: rowID) else { return }
            if let rowID, seen.insert(rowID).inserted { documents.append(document) }
        }
        let ids = documents.compactMap { $0["_id"] }
        guard ids.count == documents.count, !ids.isEmpty else { return refuseUnidentifiedRow() }
        let filter: BSONDocument =
            ids.count == 1 ? ["_id": ids[0]] : ["_id": .document(["$in": .array(BSONDocument(array: ids))])]
        let namespace = namespace
        await gate.request(.delete(namespace, filter: filter, multi: ids.count > 1), affectedCount: Int64(ids.count)) {
            [weak self] in
            guard let self else { return }
            _ = try await client.delete(filter, in: namespace, multi: ids.count > 1, maxTimeMS: maxTimeMS)
            selection = []
            await reload()
        }
    }

    /// A document's identity in the grid: its `_id`'s type and exact bytes, so `1` and `NumberLong(1)` differ. Nil
    /// without an `_id` (an `{_id: 0}` projection), and such rows can't be edited inline.
    public nonisolated static func rowID(of document: BSONDocument) -> String? {
        guard let id = document["_id"] else { return nil }
        return id.typeName + ":" + id.encodedValue.map { String(format: "%02x", $0) }.joined()
    }

    /// The loaded document with that grid identity, wherever it now sits on the page.
    public func document(withRowID rowID: String) -> BSONDocument? {
        lastPage?.documents.first { Self.rowID(of: $0) == rowID }
    }

    /// Inline edit of a top-level scalar cell (EDT-04) of the document whose grid identity is `rowID`: never a row
    /// index, which a reload can give to another document. The new text is parsed as the cell's current type (type
    /// changes need the editor). The field is found by its bytes and written like the document editor writes it
    /// (`DocumentDiff`, `DocumentWrite`), guarded by its old value: a `$set` of the field, or, for a name a path can't
    /// address (`with.dot`, `$price`, an empty name), a pipeline that writes it by its exact name. A grid row may be a
    /// projection, so an inline edit never replaces the whole document.
    ///
    /// `shownRevision` is the page revision the grid showed while the cell was edited: when a newer page has arrived
    /// since (the grid rebuilds after the model), the value the edit is guarded by isn't the one the user saw, so
    /// nothing is written.
    @discardableResult
    public func updateCell(rowID: String, key: String, text: String, shownRevision: Int? = nil) async -> Bool {
        guard !isView else {
            refuseWriteToView()
            return false
        }
        if let shownRevision, shownRevision != revision {
            gate.problem = Self.rowsChangedProblem
            return false
        }
        guard rowsHaveStoredIDs else {
            refuseUnidentifiedRow()
            return false
        }
        guard let document = document(withRowID: rowID), document["_id"] != nil else { return false }
        var fields = document.map { ($0.key, $0.value) }
        guard let position = fields.firstIndex(where: { $0.0.utf8.elementsEqual(key.utf8) }) else { return false }
        let old = fields[position].1
        let type = BSONEditType(of: old)
        guard type.isTextEditable else { return false }
        // Binary data keeps its subtype (a UUID stays a UUID; a legacy or user-defined subtype stays what it was).
        let subtype: UInt8 = if case .binary(let binary) = old { binary.subtype } else { BSONBinary.generic }
        let value: BSONValue
        switch EditableValue.parse(text, as: type, timeZone: .current, binarySubtype: subtype) {
        case .success(let parsed): value = parsed
        case .failure(let error):
            gate.problem = Problem(title: error.message, message: error.recoverySuggestion ?? "")
            return false
        }
        guard value != old else { return true }
        fields[position].1 = value
        let edited: BSONDocument
        let update: DocumentUpdate
        do {
            edited = try BSONDocument(fields)
            guard let found = try DocumentDiff.update(from: document, to: edited) else { return true }
            update = found
        } catch let error as DocumentDiffError {
            gate.problem = Problem(title: error.message, message: error.recoverySuggestion)
            return false
        } catch {
            gate.problem = Problem.unexpected(error)
            return false
        }
        guard !update.requiresReplace else {
            gate.problem = Self.duplicateFieldsProblem(key)
            return false
        }
        let filter = update.conflictGuard(for: document)
        let write = update.write(replacingWith: edited)
        let namespace = namespace
        return await gate.request(write.operation(in: namespace, filter: filter), affectedCount: 1) {
            [weak self] in
            guard let self else { return }
            let result = try await write.perform(on: client, filter: filter, in: namespace, maxTimeMS: maxTimeMS)
            if result.matched == 0 {
                throw Problem(
                    title: String(
                        localized: "documents.theDocumentChangedOn", defaultValue: "The document changed on the server"),
                    message: String(
                        localized: "documents.noLongerHasThe",
                        defaultValue: "“\(key)” no longer has the value you edited, so nothing was saved."),
                    recoverySuggestion: String(
                        localized: "documents.reloadToSeeThe", defaultValue: "Reload to see the current value."))
            }
            await reload()
        }
    }

    /// An inline edit never replaces a document (a grid row may be a projection), and only a replacement can change a
    /// document with two top-level fields of the same name.
    static func duplicateFieldsProblem(_ key: String) -> Problem {
        Problem(
            title: String(localized: "documents.cantEditThisCell", defaultValue: "Can't change “\(key)” here"),
            message: String(
                localized: "documents.thisDocumentHasTwo",
                defaultValue:
                    "This document has more than one field with the same name, so only the editor can save it."),
            recoverySuggestion: String(
                localized: "documents.openTheDocumentIn", defaultValue: "Open the document in the editor to change it.")
        )
    }

    // MARK: Explain and export (EXP-01, IO-01)

    /// An explain of the applied query (the whole query, not one page).
    public func makeExplain() -> ExplainModel {
        ExplainModel(namespace: namespace, client: client, maxTimeMS: maxTimeMS)
    }

    /// The status bar's Explain button: shows the explain sheet and explains the applied query in it.
    public func explainApplied() async {
        let explain = makeExplain()
        presentedExplain = explain
        await explain.explain(applied)
    }

    /// An export of the applied query's results (all pages).
    public func makeExport() -> ExportModel {
        let query = FindQuery(
            filter: applied.filter, projection: applied.projection, sort: applied.sort, collation: applied.collation,
            skip: applied.skip, limit: applied.limit ?? 0, maxTimeMS: 0)
        let source: ExportSource = applied == CompiledQuery() ? .collection : .query(query)
        return ExportModel(client: client, namespace: namespace, options: ExportOptions(source: source))
    }

    // MARK: Copy (DOC-06)

    /// Selected documents as mongosh syntax (pretty, typed) for ⌘C.
    public func copyText(for rows: IndexSet) -> String {
        copyText(for: rows, as: .shell)
    }

    public func copyText(for rows: IndexSet, as format: DocumentCopyFormat) -> String {
        guard let documents = lastPage?.documents else { return "" }
        let selected = rows.filter { $0 < documents.count }.map { documents[$0] }
        return format.render(selected)
    }

    /// One field of a loaded document (a grid cell), in a copy format: JSON and EJSON as the value alone, shell
    /// syntax as typed text, TSV as one field with spreadsheet formulas defused. Empty when the document or field is
    /// gone.
    public func copyText(field key: String, ofRow rowID: String?, at row: Int, as format: DocumentCopyFormat) -> String
    {
        let document = rowID.flatMap(document(withRowID:)) ?? (rowID == nil ? self.document(at: row) : nil)
        guard let value = document?[key] else { return "" }
        return Self.copyText(value, as: format)
    }

    nonisolated public static func copyText(_ value: BSONValue, as format: DocumentCopyFormat) -> String {
        switch format {
        case .json: return EJSONText.string(value)
        case .ejson: return EJSONText.string(value, canonical: true)
        case .shell:
            if case .document(let document) = value { return ShellSyntax.render(document) }
            return ShellSyntax.render(value)
        case .tsv:
            let text: String
            if case .string(let string) = value {
                text = CSVFlattener.defused(string)
            } else {
                text = ShellSyntax.render(value, style: .compact)
            }
            return text.map { $0 == "\t" || $0.isNewline ? " " : String($0) }.joined()
        }
    }

    // MARK: Loading

    /// The find for a page: keyset range after page 0 when sorting by `_id`, skip otherwise; capped by the limit.
    func findQuery(pageIndex index: Int) -> FindQuery {
        let offset = index * pageSize
        var pageLimit = pageSize
        if let limit = applied.limit { pageLimit = max(0, min(pageSize, limit - offset)) }
        var filter = applied.filter
        var skip = applied.skip + offset
        if let direction = keysetDirection, index > 0, let anchor = anchors[index] {
            let bound = Self.keysetBound(after: anchor, direction: direction)
            let both = BSONDocument(array: [.document(applied.filter), .document(bound)])
            let combined: BSONDocument = ["$and": .array(both)]
            filter = applied.filter.isEmpty ? bound : combined
            skip = 0
        }
        return FindQuery(
            filter: filter, projection: applied.projection, sort: applied.sort, collation: applied.collation,
            skip: skip, limit: pageLimit, maxTimeMS: maxTimeMS)
    }

    /// `_id`s after `anchor` in sort order (before it, descending). MongoDB sorts mixed types by bracket — MinKey,
    /// null, numbers, strings, objects, binary, ObjectId, bool, date, timestamp, … MaxKey — but `$gt`/`$lt` only
    /// match inside the anchor's own bracket, so every later (earlier) bracket is added by `$type`. Without that, a
    /// page boundary at the last string `_id` would hide every ObjectId after it.
    static func keysetBound(after anchor: BSONValue, direction: Int) -> BSONDocument {
        let comparison: BSONValue = .document((try? BSONDocument([(direction > 0 ? "$gt" : "$lt", anchor)])) ?? [:])
        let range: BSONDocument = ["_id": comparison]
        guard let bracket = idTypeBrackets.firstIndex(where: { $0.contains(anchor.typeName) }) else { return range }
        let others = (direction > 0 ? idTypeBrackets[(bracket + 1)...] : idTypeBrackets[..<bracket]).flatMap { $0 }
        guard !others.isEmpty else { return range }
        let types = BSONDocument(array: others.map { BSONValue.string($0) })
        let byType: BSONDocument = ["_id": .document(["$type": .array(types)])]
        return ["$or": .array(BSONDocument(array: [.document(range), .document(byType)]))]
    }

    /// The type brackets an `_id` can fall in, in MongoDB's sort order, as `$type` aliases. (Arrays, regexes and
    /// `undefined` can't be `_id`s.)
    static let idTypeBrackets: [[String]] = [
        ["minKey"], ["null"], ["double", "int", "long", "decimal"], ["string", "symbol"], ["object"], ["binData"],
        ["objectId"], ["bool"], ["date"], ["timestamp"], ["dbPointer"], ["javascript"], ["javascriptWithScope"],
        ["maxKey"],
    ]

    /// The query state behind the page on screen.
    private struct Committed {
        var applied: CompiledQuery
        var anchors: [Int: BSONValue]
        var pageSize: Int
        var matchCount: Loadable<Int64>
        var estimatedCount: Int64?
    }

    private var committed: Committed {
        Committed(
            applied: applied, anchors: anchors, pageSize: pageSize, matchCount: matchCount,
            estimatedCount: estimatedCount)
    }

    /// - Parameter restoring: the query state from before the intent changed it, put back if this load is
    ///   cancelled or fails while a page is on screen (paging, Count and Export then keep matching that page).
    private func load(pageIndex index: Int, restoring previous: Committed? = nil) async {
        let restoring = previous ?? committed
        inFlight?.cancel()
        generation += 1
        let current = generation
        page = .loading(progress: nil)
        queryStartedAt = Date()
        wasCancelled = false
        isAwaitingRun = false
        let query = findQuery(pageIndex: index)
        let task = Task { await perform(query, pageIndex: index, generation: current, restoring: restoring) }
        inFlight = task
        await task.value
        if current == generation { queryStartedAt = nil }
    }

    private func perform(_ query: FindQuery, pageIndex index: Int, generation current: Int, restoring: Committed)
        async
    {
        do {
            var found: DocumentPage?
            let elapsed = try await clock.measure { found = try await client.find(query, in: namespace) }
            guard current == generation, var result = found else { return }
            let offset = applied.skip + index * pageSize
            result.duration = elapsed
            result.skip = offset
            if let limit = applied.limit, index * pageSize + result.documents.count >= limit { result.hasMore = false }
            pageIndex = index
            lastPage = result
            lastPageProjection = query.projection
            if index == 0, let ran = runAwaitingFirstPage {
                runAwaitingFirstPage = nil
                onRunFinished?(ran, result)
            }
            page = .loaded(result)
            selection = []
            revision += 1
        } catch is CancellationError {
            guard current == generation else { return }
            wasCancelled = true
            finishRunWithoutPage(at: index)
            restoreIfShowingPage(restoring)
            page = lastPage.map { .loaded($0) } ?? .failed(Self.cancelledProblem)
        } catch {
            guard current == generation else { return }
            finishRunWithoutPage(at: index)
            restoreIfShowingPage(restoring)
            page = .failed(Problem.unexpected(error))
        }
    }

    /// A run's first page that never came (cancelled, failed): history still keeps the query.
    private func finishRunWithoutPage(at index: Int) {
        guard index == 0, let ran = runAwaitingFirstPage else { return }
        runAwaitingFirstPage = nil
        onRunFinished?(ran, nil)
    }

    /// A page stays on screen after a cancelled or failed load: put back the query, anchors, page size and counts
    /// that produced it. With nothing on screen, the new query stays, so Try Again retries it.
    private func restoreIfShowingPage(_ previous: Committed) {
        guard lastPage != nil else { return }
        applied = previous.applied
        anchors = previous.anchors
        pageSize = previous.pageSize
        estimatedCount = previous.estimatedCount
        if matchCount != previous.matchCount {
            countTask?.cancel()
            matchCount = previous.matchCount.isLoading ? .idle : previous.matchCount
        }
        runAwaitingFirstPage = nil
        estimateGeneration += 1  // an estimate still on its way belongs to the abandoned query
    }

    static let cancelledProblem = Problem(
        title: String(localized: "documents.queryCancelled", defaultValue: "Query cancelled"),
        message: String(
            localized: "documents.theQueryWasStopped",
            defaultValue: "The query was stopped before it returned any documents."),
        recoverySuggestion: String(
            localized: "documents.runItAgainOr",
            defaultValue: "Run it again, or narrow the filter so it finishes sooner."))

    /// The estimate is only meaningful for the whole collection, so it's cleared for filtered queries. A late answer
    /// (a newer query started, or one with a filter) is dropped.
    private func refreshEstimatedCount() async {
        estimateGeneration += 1
        let current = estimateGeneration
        guard applied.filter.isEmpty else {
            estimatedCount = nil
            return
        }
        // The query time limit, like the find beside it (QA F-M7-6: it always sent the 60 s default).
        let estimate = try? await client.estimatedCount(of: namespace, maxTimeMS: maxTimeMS)
        guard current == estimateGeneration, applied.filter.isEmpty else { return }
        estimatedCount = estimate
    }
}
