import BSONCore
import BisonDomain
import BisonDriver
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonFeatures

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

extension BSONValue {
    /// The elements of an array value; empty for anything else.
    fileprivate var arrayElements: [BSONValue] {
        if case .array(let elements) = self { return elements.values }
        return []
    }
}

private func makeModel(_ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector(), pageSize: Int = 50)
    async throws -> (DocumentsModel, ScriptedDatabaseConnector)
{
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    return (DocumentsModel(namespace: ns, client: client, pageSize: pageSize), connector)
}

@Test("the first page and estimated count load once", .spec("DOC-01", "DOC-05"))
func firstPage() async throws {
    let (model, connector) = try await makeModel()
    await model.loadIfNeeded()
    #expect(model.lastPage?.documents.count == 50)
    #expect(model.estimatedCount == 240)
    #expect(model.revision == 1)
    #expect(model.canGoToNextPage && !model.canGoToPreviousPage)
    await model.loadIfNeeded()  // already loaded
    #expect(connector.calls.finds.count == 1)
}

@Test("next and previous page move by the page size and stop at the ends", .spec("DOC-04"))
func paging() async throws {
    let (model, connector) = try await makeModel(pageSize: 100)
    await model.reload()
    await model.nextPage()
    await model.nextPage()
    #expect(model.lastPage?.range == 201...240)
    #expect(!model.canGoToNextPage)
    await model.nextPage()  // no-op at the end
    await model.previousPage()
    #expect(model.lastPage?.range == 101...200)
    await model.previousPage()
    #expect(!model.canGoToPreviousPage)
    await model.previousPage()  // no-op at the start
    #expect(connector.calls.finds.map(\.skip) == [0, 100, 200, 100, 0])
}

@Test("changing the page size reloads from the first page")
func pageSize() async throws {
    let (model, connector) = try await makeModel()
    await model.reload()
    await model.nextPage()
    await model.setPageSize(20)
    #expect(model.pageSize == 20 && model.lastPage?.range == 1...20)
    await model.setPageSize(20)  // unchanged
    await model.setPageSize(0)  // invalid
    #expect(connector.calls.finds.count == 3)
}

@Test("a slow earlier request can't overwrite a newer page")
func staleResponsesDropped() async throws {
    let (model, connector) = try await makeModel()
    await model.reload()
    connector.holdNextFind()
    let slow = Task { await model.reload() }  // held
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.page.isLoading && !model.canGoToNextPage)
    await model.setPageSize(10)  // newer request completes first
    connector.releaseFind()
    await slow.value
    #expect(model.lastPage?.documents.count == 10)
}

@Test("failures become a Problem and a retry recovers", .spec("DOC-01"))
func failure() async throws {
    let (model, connector) = try await makeModel()
    connector.failFind(with: Problem(title: "Not authorized", message: "find denied"))
    await model.reload()
    #expect(model.page.problem?.title == "Not authorized")
    connector.failFind(with: nil)
    await model.reload()
    #expect(model.lastPage?.documents.count == 50)
}

@Test("a stale failure is ignored too")
func staleFailure() async throws {
    let (model, connector) = try await makeModel()
    connector.holdNextFind()
    connector.failFind(with: Problem(title: "old", message: ""))
    let slow = Task { await model.reload() }
    try await waitWhile { !connector.isHoldingFind }
    connector.failFind(with: nil)
    await model.setPageSize(5)
    connector.failFind(with: Problem(title: "old", message: ""))
    connector.releaseFind()
    await slow.value
    #expect(model.page.value?.documents.count == 5)
}

@Test("copy renders the selected documents as typed shell syntax", .spec("DOC-06"))
func copyText() async throws {
    let (model, _) = try await makeModel()
    #expect(model.copyText(for: [0]).isEmpty)  // nothing loaded yet
    await model.reload()
    let one = model.copyText(for: [0])
    #expect(one.hasPrefix("{\n  _id: ObjectId(") && one.contains("NumberDecimal("))
    let two = model.copyText(for: [0, 1, 999])
    #expect(two.hasPrefix("[\n{") && two.hasSuffix("}\n]"))
}

@Test("the workspace hands out a cached documents model per tab, only while connected")
func workspaceDocuments() async throws {
    let model = WorkspaceModel(
        connections: [ConnectionProfile(name: "x", uri: "mongodb://h")], connector: ScriptedDatabaseConnector())
    let id = try #require(model.connections.first?.id)
    model.selection = .collection(id, database: ns.database, name: ns.collection)
    let tab = try #require(model.activeTab)
    #expect(model.documents(for: tab) == nil)
    await model.connect(id)
    let first = try #require(model.documents(for: tab))
    #expect(model.documents(for: tab) === first)
    model.selection = .collection(id, database: ns.database, name: "other")
    let second = try #require(model.activeTab)
    #expect(try #require(model.documents(for: second)) !== first)  // each collection pages on its own
    model.selection = .collection(id, database: ns.database, name: ns.collection)
    #expect(model.documents(for: tab) === first)  // and coming back restores it
    await model.refresh(id)
    #expect(model.documents(for: tab) === first)  // refresh reloads the catalog, not each collection's state
    await model.disconnect(id)
    #expect(model.documents(for: tab) == nil)
}

@Test("cancelling a running query keeps the previous page and says it was cancelled", .spec("DOC-09"))
func cancelKeepsPreviousPage() async throws {
    let (model, connector) = try await makeModel()
    await model.reload()
    connector.holdNextFind()
    let running = Task { await model.nextPage() }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    await running.value
    #expect(model.wasCancelled)
    #expect(model.lastPage?.range == 1...50)
    #expect(model.page.value?.range == 1...50)
    await model.nextPage()  // the next query clears the notice
    #expect(!model.wasCancelled && model.lastPage?.range == 51...100)
}

@Test("cancelling the very first query shows a 'cancelled' problem with a way forward", .spec("DOC-09"))
func cancelFirstQuery() async throws {
    let (model, connector) = try await makeModel()
    connector.holdNextFind()
    let running = Task { await model.reload() }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    await running.value
    #expect(model.page.problem?.title == "Query cancelled")
    model.cancel()  // nothing running: no-op
}

@Test("queries carry the default 60 s server time limit", .spec("DOC-09"))
func defaultTimeLimit() async throws {
    let (model, connector) = try await makeModel()
    await model.reload()
    #expect(connector.calls.finds.first?.maxTimeMS == 60_000)
}

// MARK: - Query bar (QRY-01/02, DOC-04/05)

@Test("running a filter, sort and projection sends them and pages the matches", .spec("QRY-01"))
func runQuery() async throws {
    let (model, connector) = try await makeModel()
    model.draft = QueryDraft(filter: "{status: 'paid'}", projection: "{status: 1}", sort: "{createdAt: -1}")
    await model.run()
    let find = try #require(connector.calls.finds.last)
    #expect(find.filter["status"] == .string("paid"))
    #expect(find.sort?["createdAt"] == .int32(-1))
    #expect(model.lastPage?.documents.count == 48)
    #expect(model.lastPage?.documents.first?.keys == ["_id", "status"])
    #expect(model.estimatedCount == nil)  // estimates describe the whole collection, not a filter
    #expect(!model.hasUnappliedChanges)
    model.draft.filter = "{status: 'new'}"
    #expect(model.hasUnappliedChanges)
}

@Test("parse errors keep the previous results and don't query", .spec("QRY-02"))
func parseErrorsDontRun() async throws {
    let (model, connector) = try await makeModel()
    await model.run()
    model.draft.filter = "{status: }"
    await model.run()
    #expect(model.error(for: .filter) != nil && model.error(for: .sort) == nil)
    #expect(connector.calls.finds.count == 1)
    #expect(model.lastPage?.documents.count == 50)
    #expect(model.hasUnappliedChanges)
    model.draft.filter = ""
    await model.run()
    #expect(model.fieldErrors.isEmpty)
}

@Test("sorting by _id pages with keyset ranges, and back again", .spec("DOC-04"))
func keysetPaging() async throws {
    let (model, connector) = try await makeModel(pageSize: 100)
    model.draft.sort = "{_id: 1}"
    await model.run()
    #expect(model.usesKeysetPaging)
    let firstIDs = model.lastPage?.documents.map { $0["_id"] }
    await model.nextPage()
    let second = try #require(connector.calls.finds.last)
    #expect(second.skip == 0)
    #expect(second.filter[path: "$or.0._id.$gt"] == firstIDs?.last ?? nil)
    #expect(model.lastPage?.range == 101...200)
    await model.nextPage()
    #expect(model.lastPage?.range == 201...240 && !model.canGoToNextPage)
    await model.previousPage()
    await model.previousPage()
    #expect(model.lastPage?.documents.map { $0["_id"] } == firstIDs)
    #expect(!model.canGoToPreviousPage)

    model.draft = QueryDraft(filter: "{status: {$ne: 'x'}}", sort: "{_id: -1}")
    await model.run()
    let newest = model.lastPage?.documents.last?["_id"]
    await model.nextPage()
    let descending = try #require(connector.calls.finds.last)
    #expect(descending.filter[path: "$and.1.$or.0._id.$lt"] == newest ?? nil)
    #expect(model.lastPage?.range == 101...200)
}

@Test("a keyset page also takes every later type bracket of _id, or earlier ones descending", .spec("DOC-04"))
func keysetTypeBrackets() throws {
    let string = DocumentsModel.keysetBound(after: "m", direction: 1)
    #expect(string[path: "$or.0._id.$gt"] == .string("m"))
    let later = try #require(string[path: "$or.1._id.$type"]).arrayElements
    #expect(later.first == .string("object") && later.last == .string("maxKey"))
    #expect(!later.contains(.string("string")) && !later.contains(.string("int")))
    let earlier = try #require(DocumentsModel.keysetBound(after: "m", direction: -1)[path: "$or.1._id.$type"])
    #expect(
        earlier.arrayElements == ["minKey", "null", "double", "int", "long", "decimal"].map { BSONValue.string($0) })
    // Nothing comes after MaxKey (or before MinKey descending): the range alone.
    #expect(DocumentsModel.keysetBound(after: .maxKey, direction: 1) == ["_id": ["$gt": .maxKey]])
    #expect(DocumentsModel.keysetBound(after: .minKey, direction: -1) == ["_id": ["$lt": .minKey]])
    // A type an _id can't have (an array) gets the plain range.
    let array: BSONValue = .array(BSONDocument(array: [1]))
    #expect(DocumentsModel.keysetBound(after: array, direction: 1) == ["_id": .document(["$gt": array])])
    let aliases = DocumentsModel.idTypeBrackets.flatMap { $0 }
    #expect(Set(aliases).count == aliases.count && !aliases.contains("array") && !aliases.contains("regex"))
}

@Test("a collation turns keyset paging off: it pages with skip", .spec("DOC-04"))
func collationPagesBySkip() async throws {
    let (model, connector) = try await makeModel(pageSize: 100)
    model.draft = QueryDraft(sort: "{_id: 1}", collation: "{locale: 'en', strength: 2}")
    await model.run()
    #expect(!model.usesKeysetPaging)
    await model.nextPage()
    let second = try #require(connector.calls.finds.last)
    #expect(second.skip == 100 && second.filter.isEmpty && second.collation?["strength"] == .int32(2))
}

// MARK: - Links and agents fill in without running (MCP-15)

@MainActor
private func linkWorkspace() -> (WorkspaceModel, ConnectionProfile, ScriptedDatabaseConnector) {
    let connector = ScriptedDatabaseConnector()
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    return (WorkspaceModel(connections: [profile], connector: connector), profile, connector)
}

@Test("a tallhorn://query link into a new tab fills in the query bar and runs nothing until Run", .spec("MCP-15"))
func linkIntoNewTabDoesNotRun() async throws {
    let (workspace, profile, connector) = linkWorkspace()
    let link = try BisonURL.prefillQuery(
        QueryPrefill(
            namespace: BisonNamespace(connectionID: profile.id, database: "qa_shop", collection: "orders"),
            draft: QueryDraft(filter: "{ status: 'paid' }")))
    await workspace.open(link)
    await workspace.confirmPendingLink()
    let documents = try #require(workspace.activeTab.flatMap { workspace.documents(for: $0) })
    await documents.loadIfNeeded()  // what the Documents view does when it appears
    #expect(connector.calls.finds.isEmpty)
    #expect(documents.isAwaitingRun && documents.draft.filter == "{ status: 'paid' }")
    #expect(documents.lastPage == nil && !documents.page.isLoading)

    await documents.run()  // the user's Run
    #expect(!documents.isAwaitingRun)
    #expect(connector.calls.finds.map { $0.filter["status"] } == [.string("paid")])
}

@Test("a query filled in before anything loaded waits; a restored tab's query still loads", .spec("MCP-15", "UI-03"))
func filledInQueriesWait() async throws {
    // An agent's show_query without execute sets the draft on a model nothing has loaded.
    let (agentShown, connector) = try await makeModel()
    agentShown.draft = QueryDraft(filter: "{ status: 'new' }")
    await agentShown.loadIfNeeded()
    #expect(connector.calls.finds.isEmpty && agentShown.isAwaitingRun)
    await agentShown.reload()  // an explicit Refresh loads what's applied, and the wait is over
    #expect(connector.calls.finds.count == 1 && !agentShown.isAwaitingRun)

    // A tab restored at launch comes with its last query, which loads as before.
    let restoredConnector = ScriptedDatabaseConnector()
    let client = try await restoredConnector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let restored = DocumentsModel(namespace: ns, client: client, draft: QueryDraft(filter: "{ status: 'paid' }"))
    await restored.loadIfNeeded()
    #expect(restoredConnector.calls.finds.count == 1 && restored.lastPage?.documents.count == 48)

    // Filling in over loaded results doesn't run either; the results stay.
    restored.draft.filter = "{ status: 'new' }"
    await restored.loadIfNeeded()
    #expect(restoredConnector.calls.finds.count == 1 && !restored.isAwaitingRun && restored.hasUnappliedChanges)
}

// MARK: - Inline edits find their document by identity (EDT-04)

@Test("an inline edit is written to the document it was made on, wherever that document now sits", .spec("EDT-04"))
func inlineEditFollowsTheDocument() async throws {
    let (model, connector) = try await makeModel(pageSize: 300)
    await model.run()
    let edited = try #require(model.document(at: 0))
    let rowID = try #require(DocumentsModel.rowID(of: edited))
    // The page changes under the edit: the document moves to the end.
    model.draft.sort = "{_id: -1}"
    await model.run()
    #expect(model.document(at: 0)?["_id"] != edited["_id"])
    #expect(DocumentsModel.rowID(of: try #require(model.document(at: 239))) == rowID)
    #expect(model.document(withRowID: rowID)?["_id"] == edited["_id"])

    #expect(await model.updateCell(rowID: rowID, key: "status", text: "archived"))
    guard case .update(let filter, _)? = connector.calls.writes.last else {
        Issue.record("expected an update")
        return
    }
    #expect(filter["_id"] == edited["_id"])
    #expect(connector.documents(in: ns).first { $0["_id"] == edited["_id"] }?["status"] == .string("archived"))

    // Not on the page any more: nothing is written.
    let writes = connector.calls.writes.count
    #expect(!(await model.updateCell(rowID: "objectId:ffff", key: "status", text: "x")))
    #expect(connector.calls.writes.count == writes)
}

@Test("row identities tell types apart and need an _id")
func rowIdentities() {
    #expect(DocumentsModel.rowID(of: ["_id": .int32(1)]) != DocumentsModel.rowID(of: ["_id": .int64(1)]))
    #expect(DocumentsModel.rowID(of: ["_id": "a"]) != DocumentsModel.rowID(of: ["_id": .symbol("a")]))
    #expect(DocumentsModel.rowID(of: ["_id": .int32(1)]) == "int:01000000")
    #expect(DocumentsModel.rowID(of: ["name": "no id"]) == nil)
}

// MARK: - Cancelled and failed runs keep the page consistent (L17, LC2)

@Test(
    "a cancelled run puts the previous query back: paging, Count and Export act on the page on screen", .spec("DOC-09"))
func cancelledRunRestoresQuery() async throws {
    let (model, connector) = try await makeModel()
    model.draft.filter = "{status: 'paid'}"
    await model.run()
    await model.count()
    #expect(model.matchCount.value == 48)
    connector.holdNextFind()
    model.draft.filter = "{status: 'new'}"
    let running = Task { await model.run() }
    try await waitWhile { !connector.isHoldingFind }
    #expect(model.matchCount == .idle && model.applied.filter["status"] == .string("new"))
    model.cancel()
    await running.value
    #expect(model.wasCancelled && model.lastPage?.documents.count == 48)
    #expect(model.applied.filter["status"] == .string("paid"))
    #expect(model.matchCount.value == 48)  // still the count of what's on screen
    #expect(model.hasUnappliedChanges)  // the query bar keeps the text that was cancelled
    guard case .query(let exported) = model.makeExport().options.source else {
        Issue.record("expected a query export")
        return
    }
    #expect(exported.filter["status"] == .string("paid"))
    await model.count()
    #expect(connector.calls.counts.last?["status"] == .string("paid"))
}

@Test("a cancelled page-size change keeps the size of the page on screen", .spec("DOC-04"))
func cancelledPageSizeRestores() async throws {
    let (model, connector) = try await makeModel(pageSize: 100)
    await model.reload()
    await model.nextPage()
    connector.holdNextFind()
    let resizing = Task { await model.setPageSize(20) }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    await resizing.value
    #expect(model.pageSize == 100 && model.lastPage?.range == 101...200)
    await model.nextPage()
    #expect(model.lastPage?.range == 201...240)
}

@Test("a failed run keeps the results on screen and says why; dismissing keeps them", .spec("DOC-01"))
func failedRunShowsProblemOverResults() async throws {
    let (model, connector) = try await makeModel()
    await model.run()
    connector.failFind(with: Problem(title: "Unknown operator", message: "$foo isn't an operator."))
    model.draft.filter = "{ $foo: 1 }"
    await model.run()
    #expect(model.failedQueryProblem?.title == "Unknown operator")
    #expect(model.lastPage?.documents.count == 50 && model.applied.filter.isEmpty)
    #expect(model.canGoToNextPage)
    model.dismissFailedQueryProblem()
    #expect(model.failedQueryProblem == nil && model.page.value?.documents.count == 50)
    model.dismissFailedQueryProblem()  // nothing to dismiss
}

@Test("a failed first run keeps its query, so Try Again runs it again", .spec("DOC-01"))
func failedFirstRunKeepsQuery() async throws {
    let (model, connector) = try await makeModel()
    connector.failFind(with: Problem(title: "Not authorized", message: ""))
    model.draft.filter = "{status: 'paid'}"
    await model.run()
    #expect(model.failedQueryProblem == nil && model.page.problem?.title == "Not authorized")
    #expect(model.applied.filter["status"] == .string("paid"))
    connector.failFind(with: nil)
    await model.run()
    #expect(model.lastPage?.documents.count == 48)
}

@Test("cancelling a reload on an empty collection doesn't call a filtered page empty", .spec("DOC-01"))
func cancelKeepsEmptyCollectionHonest() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    model.draft.filter = "{status: 'none'}"
    await model.run()
    #expect(!model.isEmptyCollection)  // a filter matched nothing; the collection isn't empty
    connector.holdNextFind()
    model.draft.filter = ""
    let running = Task { await model.run() }
    try await waitWhile { !connector.isHoldingFind }
    model.cancel()
    await running.value
    #expect(model.wasCancelled && !model.isEmptyCollection)
}

// MARK: - Reloads keep the page (L19), estimates are latest-only (L20)

@Test("after a delete or an inline edit, the page on screen reloads, not the first", .spec("EDT-04", "EDT-05"))
func editsReloadTheCurrentPage() async throws {
    let (model, connector) = try await makeModel(pageSize: 100)
    await model.reload()
    await model.nextPage()
    model.selection = [0]
    await model.deleteSelected()
    await model.gate.confirm()
    #expect(model.lastPage?.range == 101...200)
    #expect(connector.calls.finds.last?.skip == 100)
    let row = try #require(model.document(at: 3).flatMap(DocumentsModel.rowID(of:)))
    #expect(await model.updateCell(rowID: row, key: "status", text: "archived"))
    #expect(model.lastPage?.range == 101...200)

    // Keyset pages reload from their own anchor.
    model.draft.sort = "{_id: 1}"
    await model.run()
    await model.nextPage()
    let anchor = try #require(connector.calls.finds.last).filter[path: "$or.0._id.$gt"]
    await model.reload()
    #expect(connector.calls.finds.last?.filter[path: "$or.0._id.$gt"] == anchor)
    #expect(model.lastPage?.range == 101...200)
}

@Test("deleting everything on the last page steps back a page", .spec("EDT-05"))
func emptiedPageStepsBack() async throws {
    let (model, _) = try await makeModel(pageSize: 100)
    await model.reload()
    await model.nextPage()
    await model.nextPage()
    #expect(model.lastPage?.range == 201...240)
    model.selection = IndexSet(0..<40)
    await model.deleteSelected()
    await model.gate.confirm()
    #expect(model.lastPage?.range == 101...200)
}

/// A client whose estimated count waits until released, to deliver it late.
nonisolated private final class HeldEstimateClient: DatabaseClient {
    let base: any DatabaseClient
    private let gate = Mutex<(held: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    init(_ base: any DatabaseClient) { self.base = base }

    func holdNextEstimate() { gate.withLock { $0.held = true } }
    var isHoldingEstimate: Bool { gate.withLock { $0.waiter != nil } }
    func releaseEstimate() {
        let waiter = gate.withLock { state in
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func estimatedCount(of namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int64 {
        if gate.withLock({ state in
            defer { state.held = false }
            return state.held
        }) {
            await withCheckedContinuation { waiter in gate.withLock { $0.waiter = waiter } }
        }
        return try await base.estimatedCount(of: namespace, maxTimeMS: maxTimeMS)
    }

    func listDatabases() async throws -> [DatabaseInfo] { try await base.listDatabases() }
    func listCollections(in database: String, maxTimeMS: Int32) async throws -> [CollectionInfo] {
        try await base.listCollections(in: database, maxTimeMS: maxTimeMS)
    }
    func find(_ query: FindQuery, in namespace: MongoNamespace) async throws -> DocumentPage {
        try await base.find(query, in: namespace)
    }
    func count(_ filter: BSONDocument, in namespace: MongoNamespace, collation: BSONDocument?, maxTimeMS: Int32)
        async throws -> Int64
    {
        try await base.count(filter, in: namespace, collation: collation, maxTimeMS: maxTimeMS)
    }
    func sample(_ size: Int, in namespace: MongoNamespace) async throws -> [BSONDocument] {
        try await base.sample(size, in: namespace)
    }
    func insert(_ documents: [BSONDocument], into namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> [BSONValue]
    { try await base.insert(documents, into: namespace, maxTimeMS: maxTimeMS) }
    func update(
        _ filter: BSONDocument, with update: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.update(filter, with: update, in: namespace, multi: multi, maxTimeMS: maxTimeMS)
    }
    func replace(
        _ filter: BSONDocument, with replacement: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
    }
    func update(
        _ filter: BSONDocument, pipeline: [BSONDocument], in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        try await base.update(filter, pipeline: pipeline, in: namespace, maxTimeMS: maxTimeMS)
    }
    func delete(_ filter: BSONDocument, in namespace: MongoNamespace, multi: Bool, maxTimeMS: Int32) async throws
        -> Int64
    { try await base.delete(filter, in: namespace, multi: multi, maxTimeMS: maxTimeMS) }
    func aggregate(_ pipeline: [BSONDocument], in namespace: MongoNamespace, options: AggregateOptions) async throws
        -> [BSONDocument]
    { try await base.aggregate(pipeline, in: namespace, options: options) }
    func listIndexes(in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> [IndexInfo] {
        try await base.listIndexes(in: namespace, maxTimeMS: maxTimeMS)
    }
    func createIndex(keys: BSONDocument, options: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws -> String
    { try await base.createIndex(keys: keys, options: options, in: namespace, maxTimeMS: maxTimeMS) }
    func dropIndex(named name: String, in namespace: MongoNamespace, maxTimeMS: Int32) async throws {
        try await base.dropIndex(named: name, in: namespace, maxTimeMS: maxTimeMS)
    }
    func setIndexHidden(_ hidden: Bool, named name: String, in namespace: MongoNamespace, maxTimeMS: Int32)
        async throws
    { try await base.setIndexHidden(hidden, named: name, in: namespace, maxTimeMS: maxTimeMS) }
    func explain(_ target: ExplainTarget, in namespace: MongoNamespace, maxTimeMS: Int32) async throws
        -> BSONDocument
    { try await base.explain(target, in: namespace, maxTimeMS: maxTimeMS) }
    func stream(
        _ target: ExplainTarget, in namespace: MongoNamespace, batchSize: Int,
        _ body: ([BSONDocument]) async throws -> Void
    ) async throws -> Int { try await base.stream(target, in: namespace, batchSize: batchSize, body) }
    func close() async { await base.close() }
}

@Test("a late estimated count for an earlier query never overwrites a filtered query's state", .spec("DOC-05"))
func lateEstimateIgnored() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = HeldEstimateClient(try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h")))
    let model = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    client.holdNextEstimate()
    let first = Task { await model.run() }  // unfiltered: asks for the estimate, which is slow
    try await waitWhile { !client.isHoldingEstimate }
    model.draft.filter = "{status: 'paid'}"
    await model.run()  // filtered: no estimate
    #expect(model.estimatedCount == nil)
    client.releaseEstimate()
    await first.value
    #expect(model.estimatedCount == nil && model.applied.filter["status"] == .string("paid"))
}

// MARK: - Copying one cell (DOC-06)

@Test("one cell copies as JSON, EJSON, shell syntax or a TSV field, by its document's identity", .spec("DOC-06"))
func copyOneCell() async throws {
    let (model, _) = try await makeModel()
    await model.run()
    let document = try #require(model.document(at: 2))
    let row = DocumentsModel.rowID(of: document)
    #expect(model.copyText(field: "_id", ofRow: row, at: 2, as: .json).hasPrefix(#"{ "$oid" : ""#))
    #expect(model.copyText(field: "_id", ofRow: row, at: 2, as: .shell).hasPrefix(#"ObjectId(""#))
    #expect(model.copyText(field: "total", ofRow: row, at: 2, as: .ejson).hasPrefix(#"{ "$numberDecimal""#))
    #expect(model.copyText(field: "status", ofRow: row, at: 2, as: .tsv) == "shipped")
    #expect(model.copyText(field: "status", ofRow: row, at: 2, as: .json) == #""shipped""#)
    #expect(model.copyText(field: "missing", ofRow: row, at: 2, as: .json).isEmpty)
    #expect(model.copyText(field: "status", ofRow: "objectId:00", at: 2, as: .json).isEmpty)  // gone
    #expect(model.copyText(field: "status", ofRow: nil, at: 2, as: .tsv) == "shipped")  // no _id: by position

    #expect(DocumentsModel.copyText(.string("=1+1\tx"), as: .tsv) == "'=1+1 x")
    #expect(DocumentsModel.copyText(.int64(-5), as: .tsv) == #"NumberLong("-5")"#)
    #expect(DocumentsModel.copyText(.document(["a": 1]), as: .shell) == "{\n  a: 1\n}")
}

@Test("limit caps the total across pages; skip starts later", .spec("DOC-04"))
func limitAndSkip() async throws {
    let (model, connector) = try await makeModel(pageSize: 50)
    model.draft = QueryDraft(limit: "70", skip: "10")
    await model.run()
    #expect(model.lastPage?.range == 11...60)
    #expect(model.canGoToNextPage)
    await model.nextPage()
    #expect(connector.calls.finds.last?.limit == 20)
    #expect(connector.calls.finds.last?.skip == 60)
    #expect(model.lastPage?.range == 61...80)
    #expect(!model.canGoToNextPage)
}

@Test("count is explicit for filters, cancellable, and time-limited", .spec("DOC-05"))
func explicitCount() async throws {
    let (model, connector) = try await makeModel()
    model.draft.filter = "{status: 'failed'}"
    await model.run()
    #expect(model.matchCount == .idle)
    await model.count()
    #expect(model.matchCount.value == 48)

    connector.holdNextCount()
    let running = Task { await model.count() }
    try await waitWhile { !connector.isHoldingCount }
    #expect(model.matchCount.isLoading)
    model.cancelCount()
    await running.value
    #expect(model.matchCount == .idle)

    connector.failCount(with: Problem(title: "Too slow", message: ""))
    await model.count()
    #expect(model.matchCount.problem?.title == "Too slow")
    await model.run()  // a new query forgets the old count
    #expect(model.matchCount == .idle)
    #expect(DocumentsModel.countTimeLimitMS == 30_000)
}

@Test("copy supports JSON, canonical EJSON, shell syntax and TSV", .spec("DOC-06"))
func copyFormats() async throws {
    let (model, _) = try await makeModel()
    await model.run()
    let json = model.copyText(for: [0], as: .json)
    #expect(json.contains(#""$oid""#) && json.contains(#""$numberDecimal""#))
    #expect(model.copyText(for: [0], as: .ejson).contains(#""$date" : { "$numberLong""#))
    #expect(model.copyText(for: [0, 1], as: .json).hasPrefix("[\n{"))
    let tsv = model.copyText(for: [0, 1], as: .tsv).split(separator: "\n")
    #expect(tsv.count == 3 && tsv[0].hasPrefix("_id\tuserEmail"))
    #expect(tsv[1].contains("\tuser0@example.com\t"))
    #expect(model.copyText(for: [], as: .shell).isEmpty)
    #expect(DocumentCopyFormat.allCases.allSatisfy { !$0.title.isEmpty })
}

@Test("re-running a history entry fills in every field and runs it", .spec("QRY-04"))
func rerunHistoryEntry() async throws {
    let (model, connector) = try await makeModel()
    let entry = QueryHistoryEntry.find(
        connectionID: UUID(), namespace: ns, filter: "{status: 'paid'}", sort: "{_id: -1}", limit: "5")
    await model.run(entry)
    #expect(model.draft.filter == "{status: 'paid'}" && model.draft.sort == "{_id: -1}" && model.draft.limit == "5")
    #expect(connector.calls.finds.last?.filter["status"] == .string("paid"))
    #expect(model.lastPage?.documents.count == 5)
}

@Test("field-path suggestions come from the sampled schema, for document fields only", .spec("QRY-03"))
func fieldSuggestions() async throws {
    let (model, _) = try await makeModel()
    await model.loadSchemaIfNeeded()
    let labels = model.suggestions(for: .filter, text: "{ us", cursor: 4).map(\.label)
    #expect(labels.contains("userEmail"))
    #expect(!model.suggestions(for: .sort, text: "{ st", cursor: 4).isEmpty)
    #expect(!model.suggestions(for: .projection, text: "{ to", cursor: 4).isEmpty)
    _ = model.suggestions(for: .collation, text: "{ lo", cursor: 4)
    #expect(model.suggestions(for: .limit, text: "1", cursor: 1).isEmpty)
    #expect(model.suggestions(for: .skip, text: "1", cursor: 1).isEmpty)
}

@Test("a tab keeps its query text across relaunch", .spec("UI-03"))
func tabRemembersQuery() async throws {
    let store = InMemoryWorkspaceStateStore()
    let profile = ConnectionProfile(name: "x", uri: "mongodb://h")
    let model = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store)
    await model.connect(profile.id)
    model.selection = .collection(profile.id, database: "qa_shop", name: "orders")
    let documents = try #require(model.activeTab.flatMap { model.documents(for: $0) })
    documents.draft.filter = "{status: 'paid'}"
    await documents.run()
    #expect(store.load().tabs.first?.queryText == ["filter": "{status: 'paid'}"])

    let relaunched = WorkspaceModel(connections: [profile], connector: ScriptedDatabaseConnector(), stateStore: store)
    await relaunched.connect(profile.id)
    let restored = try #require(relaunched.activeTab.flatMap { relaunched.documents(for: $0) })
    #expect(restored.draft.filter == "{status: 'paid'}")
}
