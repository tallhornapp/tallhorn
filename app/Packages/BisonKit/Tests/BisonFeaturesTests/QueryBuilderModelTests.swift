import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteStorage
import SuiteTestSupport
import Synchronization
import Testing

private let shop = "qa_shop"

private func makeBuilder(store: any SavedQueryStore = InMemorySavedQueries()) -> (
    QueryBuilderModel, WorkspaceModel, UUID
) {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let workspace = WorkspaceModel(connections: [profile], connector: InMemoryDatabaseConnector())
    // Its own count of scripts left looping: the real one is shared by every test running at the same time.
    let builder = QueryBuilderModel(workspace: workspace, store: store, abandonedRuns: { 0 })
    return (builder, workspace, profile.id)
}

@Test("a query runs on the chosen connection and database; the text can name the collection", .spec("QRY-09"))
func runsOnTarget() async throws {
    let (builder, _, id) = makeBuilder()
    builder.text = "db.orders.find({ status: 'paid' }).limit(3)"
    await builder.runAndWait()
    #expect(builder.error?.message.contains("connection") == true)
    builder.target.connectionID = id
    await builder.loadTargetLists()
    #expect(builder.databases.contains(shop))
    builder.target.database = shop
    await builder.loadTargetLists()
    #expect(builder.collections.contains("orders"))
    await builder.runAndWait()
    guard case .loaded(.documents(let documents, _)) = builder.result else {
        Issue.record("expected documents, got \(builder.result)")
        return
    }
    #expect(documents.count == 3 && documents.allSatisfy { $0["status"] == "paid" })
    #expect(builder.resultNamespace == MongoNamespace(database: shop, collection: "orders"))
    #expect(builder.status.hasPrefix("first 3 documents") || builder.status.hasPrefix("3 documents"))
    #expect(builder.resultDocuments.count == 3)
    // A bare filter needs a chosen collection.
    builder.text = "{ status: 'paid' }"
    await builder.runAndWait()
    #expect(builder.error?.message.contains("collection") == true)
    builder.target.collection = "orders"
    await builder.runAndWait()
    #expect(builder.result.value != nil && builder.error == nil)
}

@Test("choosing another connection or database in the pickers clears the narrower choices", .spec("QRY-09"))
func targetCascade() {
    let (builder, _, id) = makeBuilder()
    builder.target = QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders")
    #expect(builder.target.collection == "orders")
    builder.databaseChoice = shop  // the same database: nothing changes
    builder.connectionChoice = id
    #expect(builder.target == QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders"))
    builder.databaseChoice = "other"
    #expect(builder.target == QueryBuilderModel.Target(connectionID: id, database: "other"))
    builder.target.collection = "x"
    builder.connectionChoice = nil
    #expect(builder.target == QueryBuilderModel.Target())
    #expect(builder.connectionChoice == nil && builder.databaseChoice == nil)
    #expect(builder.databases.isEmpty && builder.collections.isEmpty && builder.targetDescription == nil)
}

@Test("a whole new target keeps its database and collection, even on another connection", .spec("QRY-09", "QRY-05"))
func wholeTargetKeepsItsNamespace() {
    let (builder, _, id) = makeBuilder()
    let production = UUID()
    let orders = MongoNamespace(database: shop, collection: "orders")
    builder.target = QueryBuilderModel.Target(connectionID: production, database: shop, collection: "orders")
    // A saved query (or an agent's open_query_in_builder) for the same names on another connection.
    builder.open(SavedQuery(name: "Paid", scope: .collection(connectionID: id, namespace: orders), text: "{}"))
    #expect(builder.target == QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders"))
    builder.target = QueryBuilderModel.Target(connectionID: production, database: shop, collection: "orders")
    #expect(builder.target == QueryBuilderModel.Target(connectionID: production, database: shop, collection: "orders"))
}

@Test("opening a saved query over unsaved text asks first; Cancel keeps the text", .spec("QRY-05"))
func openingAsksBeforeReplacingUnsavedText() {
    let (builder, _, _) = makeBuilder()
    let paid = SavedQuery(name: "Paid", scope: .global, text: "{ status: 'paid' }")
    let all = SavedQuery(name: "All", scope: .global, text: "{}")
    let typed = "db.orders.find({ draft: true })"
    builder.text = typed  // typed, never saved
    builder.requestOpen(paid)
    #expect(builder.pendingOpen == paid && builder.text == typed && builder.current == nil)
    builder.cancelPendingOpen()
    #expect(builder.pendingOpen == nil && builder.text == typed && builder.current == nil)

    builder.requestOpen(paid)
    builder.open(paid)  // the user chose Replace
    #expect(builder.pendingOpen == nil && builder.text == paid.text && builder.current == paid)

    builder.requestOpen(all)  // the open query is unchanged: nothing to lose
    #expect(builder.pendingOpen == nil && builder.current == all)
    builder.text += " "
    builder.requestOpen(paid)
    #expect(builder.pendingOpen == paid && builder.current == all)
    builder.cancelPendingOpen()
    builder.text = paid.text  // the editor already holds that text: nothing to lose
    builder.requestOpen(paid)
    #expect(builder.pendingOpen == nil && builder.current == paid)
    builder.newQuery()
    builder.requestOpen(all)  // an empty editor
    #expect(builder.pendingOpen == nil && builder.current == all)
}

@Test("count and distinct results, parse errors, and writes wait for confirmation", .spec("QRY-09", "QRY-10"))
func resultKinds() async throws {
    let (builder, _, id) = makeBuilder()
    builder.target = QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders")
    builder.text = "db.orders.countDocuments({ status: 'paid' })"
    await builder.runAndWait()
    guard case .loaded(.count(let count)) = builder.result else {
        Issue.record("expected a count")
        return
    }
    #expect(count > 0 && builder.status.hasPrefix("count:"))
    #expect(builder.resultDocuments == [["count": .int64(count)]])
    builder.text = "db.orders.find({ status: })"
    await builder.runAndWait()
    #expect(builder.error != nil)
    builder.text = "x"  // editing clears the error
    #expect(builder.error == nil)
    // Writes, as a script or a write pipeline, ask first; declining stops them.
    for text in ["db.orders.deleteMany({})", "[{ $out: 'copy' }]"] {
        builder.text = text
        builder.run()
        while builder.scriptGate?.pending == nil, builder.isRunning { await Task.yield() }
        #expect(builder.scriptGate?.pending != nil, "\(text)")
        builder.scriptGate?.cancel()
        while builder.isRunning { await Task.yield() }
        #expect(builder.error?.message.contains("cancelled") == true, "\(text)")
    }
    // Confirmed, the pipeline runs and says so.
    builder.text = "[{ $match: { status: 'paid' } }, { $out: 'paid_copy' }]"
    builder.run()
    try await waitWhile { builder.scriptGate?.pending == nil && builder.isRunning }
    #expect(await builder.scriptGate?.confirm() == true)
    try await waitWhile { builder.isRunning }
    #expect(builder.console.last?.text == "qa_shop.orders: the pipeline ran.")
    #expect(builder.targetDescription == "Local · qa_shop.orders")
}

@Test("Show More reads the next page and appends it", .spec("QRY-09"))
func showMore() async throws {
    let (builder, workspace, id) = makeBuilder()
    workspace.queryDefaults = { QueryDefaults(pageSize: 20) }
    builder.target = QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders")
    builder.text = "db.orders.find().sort({ _id: 1 })"
    await builder.runAndWait()
    #expect(builder.hasMore)
    let first = builder.resultDocuments
    await builder.loadMore()
    #expect(builder.resultDocuments.count > first.count)
    #expect(Array(builder.resultDocuments.prefix(first.count)) == first)
}

/// Each connection on its own fake deployment, by URI.
private struct RoutingConnector: DatabaseConnector {
    let deployments: [String: ScriptedDatabaseConnector]

    func connect(to profile: ConnectionProfile) async throws -> any DatabaseClient {
        guard let deployment = deployments[profile.uri] else { throw FakeError("no deployment") }
        return try await deployment.connect(to: profile)
    }
}

@Test("Show More reads from where the results came from, even after the target changed", .spec("QRY-09"))
func showMoreReadsFromTheResultsSource() async throws {
    let local = ConnectionProfile(name: "Local", uri: "mongodb://local")
    let other = ConnectionProfile(name: "Other", uri: "mongodb://other")
    let localDeployment = ScriptedDatabaseConnector()
    let otherDeployment = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(
        connections: [local, other],
        connector: RoutingConnector(deployments: [local.uri: localDeployment, other.uri: otherDeployment]))
    workspace.queryDefaults = { QueryDefaults(pageSize: 20) }
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    builder.target = QueryBuilderModel.Target(connectionID: local.id, database: shop, collection: "orders")
    builder.text = "db.orders.find().sort({ _id: 1 })"
    await builder.runAndWait()
    #expect(builder.hasMore && builder.resultDocuments.count == 20)
    await workspace.connect(other.id)
    builder.target = QueryBuilderModel.Target(connectionID: other.id, database: "elsewhere", collection: "users")

    await builder.loadMore()
    #expect(builder.resultDocuments.count == 40)  // qa_shop.orders' second page, not elsewhere.users
    #expect(localDeployment.calls.finds.map(\.skip) == [0, 20])
    #expect(otherDeployment.calls.finds.isEmpty)
}

@Test("a Show More that finishes after a newer run is dropped", .spec("QRY-09"))
func staleShowMoreDropped() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    workspace.queryDefaults = { QueryDefaults(pageSize: 20) }
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: shop, collection: "orders")
    builder.text = "db.orders.find().sort({ _id: 1 })"
    await builder.runAndWait()
    #expect(builder.hasMore)

    connector.holdNextFind()
    let page = Task { await builder.loadMore() }
    try await waitWhile { !connector.isHoldingFind }
    #expect(builder.isLoadingMore)
    builder.text = "db.orders.find({ status: 'paid' }).limit(3)"
    await builder.runAndWait()  // a newer run replaces the results while the page is read
    #expect(!builder.isLoadingMore)
    let newer = builder.resultDocuments
    connector.releaseFind()
    await page.value
    #expect(builder.resultDocuments == newer && newer.count == 3)
    #expect(!builder.isLoadingMore)
}

@Test("a failed Show More says why, unless a newer run already replaced the results", .spec("QRY-09"))
func failedShowMore() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    workspace.queryDefaults = { QueryDefaults(pageSize: 20) }
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: shop, collection: "orders")
    builder.text = "db.orders.find().sort({ _id: 1 })"
    await builder.runAndWait()

    // The page fails after a newer run: nothing to report about results no longer shown.
    connector.holdNextFind()
    let page = Task { await builder.loadMore() }
    try await waitWhile { !connector.isHoldingFind }
    await builder.runAndWait()
    let newer = builder.resultDocuments
    connector.failFind(with: Problem(title: "Lost the cursor", message: "gone"))
    connector.releaseFind()
    await page.value
    #expect(builder.problem == nil && builder.resultDocuments == newer)

    // The page for the results on screen fails: it says so, and the results stay.
    await builder.loadMore()
    #expect(builder.problem?.title == "Lost the cursor" && builder.resultDocuments == newer)
    #expect(!builder.isLoadingMore)
}

@Test("a failing connection shows its problem", .spec("QRY-09"))
func failingConnection() async {
    let profile = ConnectionProfile(name: "Down", uri: "mongodb://down")
    let connector = ScriptedDatabaseConnector()
    connector.failConnect(with: Problem(title: "Can't reach down", message: "refused"))
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: "d", collection: "c")
    builder.text = "{}"
    await builder.runAndWait()
    guard case .failed(let problem) = builder.result else {
        Issue.record("expected a failure")
        return
    }
    #expect(problem.title == "Can't reach down")
}

@Test("cancelling a running query goes back to idle", .spec("QRY-09"))
func cancelBuilderRun() async throws {
    let profile = ConnectionProfile(name: "Slow", uri: "mongodb://h")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile], connector: connector)
    await workspace.connect(profile.id)
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: shop, collection: "orders")
    builder.text = "[{ $match: {} }]"
    connector.holdNextAggregate()
    builder.run()
    #expect(builder.isRunning)
    for _ in 0..<10_000 where !connector.isHoldingAggregate { await Task.yield() }
    #expect(connector.isHoldingAggregate)
    builder.cancel()
    #expect(!builder.isRunning && builder.result == .idle)
}

@Test("saving to a collection or globally, reopening, updating and deleting", .spec("QRY-05"))
func savedQueriesLifecycle() async throws {
    let store = InMemorySavedQueries()
    let (builder, _, id) = makeBuilder(store: store)
    builder.text = "db.orders.find({ status: 'paid' })"
    #expect(await builder.save(name: "  ", folder: nil, global: false) == nil)
    #expect(builder.problem != nil)
    #expect(await builder.save(name: "Paid", folder: nil, global: false) == nil)  // no connection chosen yet
    builder.dismissProblem()
    builder.target = QueryBuilderModel.Target(connectionID: id, database: shop)
    let paid = try #require(await builder.save(name: "Paid", folder: "Reports", global: false))
    #expect(
        paid.scope == .collection(connectionID: id, namespace: MongoNamespace(database: shop, collection: "orders")))
    #expect(builder.current == paid && !builder.hasUnsavedChanges)

    builder.newQuery()
    #expect(builder.current == nil && builder.text.isEmpty && !builder.hasUnsavedChanges)
    builder.text = "{ total: { $gt: 100 } }"
    let big = try #require(await builder.save(name: "Big orders", folder: " ", global: true))
    #expect(big.scope == .global && big.folder == nil)
    #expect(builder.folders == ["Reports"])

    // The list shows global queries anywhere, collection ones on their collection.
    builder.target = QueryBuilderModel.Target(connectionID: id, database: shop, collection: "users")
    #expect(builder.visibleSavedQueries.map(\.name) == ["Big orders"])
    builder.target.collection = "orders"
    #expect(Set(builder.visibleSavedQueries.map(\.name)) == ["Paid", "Big orders"])
    builder.search = "paid"
    #expect(builder.visibleSavedQueries.map(\.name) == ["Paid"])
    builder.search = ""

    builder.target = QueryBuilderModel.Target()
    builder.open(paid)
    #expect(builder.target == QueryBuilderModel.Target(connectionID: id, database: shop, collection: "orders"))
    #expect(builder.text == paid.text)
    builder.text += ".limit(5)"
    #expect(builder.hasUnsavedChanges)
    #expect(await builder.saveChanges())
    #expect(try await store.all().first { $0.id == paid.id }?.text.hasSuffix(".limit(5)") == true)

    await builder.rename(paid.id, to: "Paid orders", folder: "Finance")
    #expect(builder.current?.name == "Paid orders" && builder.current?.folder == "Finance")
    await builder.delete(paid.id)
    #expect(builder.current == nil)
    await builder.reloadSavedQueries()
    #expect(builder.savedQueries.map(\.name) == ["Big orders"])
    #expect(!(await builder.saveChanges()))
}

@Test("store failures are reported instead of lost", .spec("QRY-05"))
func storeFailures() async {
    let (builder, _, _) = makeBuilder(store: FailingSavedQueries())
    await builder.reloadSavedQueries()
    #expect(builder.problem != nil)
    builder.text = "{}"
    #expect(await builder.save(name: "x", folder: nil, global: true) == nil)
    #expect(builder.problem?.title == "Couldn't save the query")
    await builder.delete(UUID())
    #expect(builder.problem != nil)
}

private func savedQueriesURL() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "bison-sq-\(UUID().uuidString)/SavedQueries.json")
}

@Test("saved queries persist in a local JSON file, and a deleted connection's go with it", .spec("QRY-05"))
func fileSavedQueries() async throws {
    let url = savedQueriesURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let store = FileSavedQueries(url: url)
    #expect(try await store.all().isEmpty)  // no file yet
    let connection = UUID()
    let namespace = MongoNamespace(database: "d", collection: "c")
    let created = Date(timeIntervalSince1970: 1_800_000_000.5)  // whole milliseconds; the file keeps no finer
    let local = SavedQuery(
        name: "b", folder: "F", scope: .collection(connectionID: connection, namespace: namespace),
        text: "db.c.find({ n: NumberLong(\"9007199254740993\") })", createdAt: created)
    let global = SavedQuery(name: "a", scope: .global, text: "[]", createdAt: created)
    try await store.save(local)
    try await store.save(global)
    var renamed = local
    renamed.name = "c"
    try await store.save(renamed)

    // A fresh store reads exactly what was written: text, scope and millisecond dates.
    let reopened = FileSavedQueries(url: url)
    #expect(try await reopened.all() == [global, renamed])
    let json = try String(contentsOf: url, encoding: .utf8)
    #expect(json.contains(#""format" : "tallhorn.savedQueries""#) && json.contains(#""version" : 1"#))
    #expect(json.contains("2027-01-15T08:00:00.500Z"))

    try await reopened.deleteQueries(ofConnection: connection)
    #expect(try await FileSavedQueries(url: url).all() == [global])
    try await reopened.delete(global.id)
    #expect(try await FileSavedQueries(url: url).all().isEmpty)

    let memory = InMemorySavedQueries([local, global])
    try await memory.deleteQueries(ofConnection: connection)
    #expect(try await memory.all() == [global])
}

@Test("an unreadable file is kept aside and a newer format is never overwritten", .spec("QRY-05"))
func fileSavedQueriesSafety() async throws {
    let url = savedQueriesURL()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    try Data("{ not json".utf8).write(to: url)
    let store = FileSavedQueries(url: url)
    #expect(try await store.all().isEmpty)
    let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("unreadable") }
    #expect(aside.count == 1)
    try await store.save(SavedQuery(name: "new", scope: .global, text: "{}"))
    #expect(try await FileSavedQueries(url: url).all().map(\.name) == ["new"])

    let newer = #"{ "format": "tallhorn.savedQueries", "version": 2, "queries": [] }"#
    try Data(newer.utf8).write(to: url)
    let future = FileSavedQueries(url: url)
    await #expect(throws: FileSavedQueries.StoreError.newerFormat(2)) { try await future.all() }
    await #expect(throws: FileSavedQueries.StoreError.newerFormat(2)) {
        try await future.save(SavedQuery(name: "x", scope: .global, text: "{}"))
    }
    #expect(try String(contentsOf: url, encoding: .utf8) == newer)

    // An entry with half a scope is skipped rather than guessed.
    let partial = """
        { "format": "tallhorn.savedQueries", "version": 1, "queries": [
          { "id": "\(UUID().uuidString)", "name": "half", "database": "d", "text": "{}",
            "createdAt": "2027-01-15T08:00:00.000Z", "updatedAt": "2027-01-15T08:00:00.000Z" } ] }
        """
    try Data(partial.utf8).write(to: url)
    #expect(try await FileSavedQueries(url: url).all().isEmpty)
}

@Test("a file of another format is kept aside as it is, not read as saved queries", .spec("QRY-05"))
func savedQueriesOfAnotherFormat() async throws {
    let url = savedQueriesURL()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let other = """
        { "format": "other.savedQueries", "version": 1, "queries": [
          { "id": "\(UUID().uuidString)", "name": "theirs", "text": "{}",
            "createdAt": "2027-01-15T08:00:00.000Z", "updatedAt": "2027-01-15T08:00:00.000Z" } ] }
        """
    try Data(other.utf8).write(to: url)
    let store = FileSavedQueries(url: url)
    #expect(try await store.all().isEmpty)
    try await store.save(SavedQuery(name: "ours", scope: .global, text: "{}"))
    #expect(try await FileSavedQueries(url: url).all().map(\.name) == ["ours"])
    let aside = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("unreadable") }
    #expect(aside.count == 1)
    #expect(try String(contentsOf: directory.appending(path: try #require(aside.first)), encoding: .utf8) == other)
}

@Test("a file that can't be read is an error, never an empty list that the next save would write", .spec("QRY-05"))
func unreadableSavedQueriesFile() async throws {
    let url = savedQueriesURL()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    // A folder where the file should be: reading fails, and not with "no such file".
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let store = FileSavedQueries(url: url)
    await #expect(throws: (any Error).self) { try await store.all() }
    await #expect(throws: (any Error).self) {
        try await store.save(SavedQuery(name: "lost", scope: .global, text: "{}"))
    }
    // Nothing was cached: once the file reads, its queries are there.
    try FileManager.default.removeItem(at: url)
    try await FileSavedQueries(url: url).save(SavedQuery(name: "kept", scope: .global, text: "{}"))
    #expect(try await store.all().map(\.name) == ["kept"])
}

@Test("a newer Tallhorn's file is left alone whatever its entries look like", .spec("QRY-05"))
func newerSavedQueriesFileUntouched() async throws {
    let url = savedQueriesURL()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let newer = #"{ "format": "tallhorn.savedQueries", "version": 3, "queries": [{ "id": 7, "kind": "chart" }] }"#
    try Data(newer.utf8).write(to: url)
    let store = FileSavedQueries(url: url)
    await #expect(throws: FileSavedQueries.StoreError.newerFormat(3)) { try await store.all() }
    await #expect(throws: FileSavedQueries.StoreError.newerFormat(3)) {
        try await store.save(SavedQuery(name: "x", scope: .global, text: "{}"))
    }
    #expect(try String(contentsOf: url, encoding: .utf8) == newer)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["SavedQueries.json"])
}

@Test("an unreadable file that can't be moved aside is never written over", .spec("QRY-05"))
func savedQueriesMoveAsideFailure() async throws {
    let writes = Mutex(0)
    let files = FileSavedQueries.Files(
        read: { _ in Data("{ not json".utf8) },
        write: { _, _ in writes.withLock { $0 += 1 } },
        move: { _, _ in throw CocoaError(.fileWriteNoPermission) })
    let store = FileSavedQueries(url: URL(filePath: "/nonexistent/SavedQueries.json"), files: files)
    await #expect(throws: CocoaError.self) { try await store.save(SavedQuery(name: "x", scope: .global, text: "{}")) }
    await #expect(throws: CocoaError.self) { try await store.all() }
    #expect(writes.withLock { $0 } == 0)

    // Any other read error is an error too, never "no queries yet".
    let failing = FileSavedQueries(
        url: URL(filePath: "/nonexistent/SavedQueries.json"),
        files: FileSavedQueries.Files(
            read: { _ in throw FakeError("disk") }, write: { _, _ in writes.withLock { $0 += 1 } }, move: { _, _ in }))
    await #expect(throws: FakeError.self) { try await failing.save(SavedQuery(name: "x", scope: .global, text: "{}")) }
    #expect(writes.withLock { $0 } == 0)
}

@Test("saved-query file reads and writes run off the main actor", .spec("QRY-05"))
func savedQueriesFileIOOffMain() async throws {
    let onMain = Mutex<[Bool]>([])
    for missing: any Error in [CocoaError(.fileReadNoSuchFile), POSIXError(.ENOENT)] {
        let files = FileSavedQueries.Files(
            read: { _ in
                onMain.withLock { $0.append(pthread_main_np() != 0) }
                throw missing
            },
            write: { _, _ in onMain.withLock { $0.append(pthread_main_np() != 0) } },
            move: { _, _ in })
        let store = FileSavedQueries(url: URL(filePath: "/nonexistent/SavedQueries.json"), files: files)
        #expect(try await store.all().isEmpty)  // no file yet
        try await store.save(SavedQuery(name: "x", scope: .global, text: "{}"))
        try await store.delete(UUID())
        try await store.deleteQueries(ofConnection: UUID())
    }
    #expect(onMain.withLock { $0 } == Array(repeating: false, count: 8))
}

@Test("deleting a connection forgets its saved queries", .spec("QRY-05"))
func connectionDeletionCleansUp() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-qb-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let environment = AppEnvironment.live(configuration: LaunchConfiguration(mode: .qa, dataDirectory: directory))
    let profile = ConnectionProfile(name: "x", uri: "mongodb://h")
    #expect(environment.workspace.add(profile))
    let builder = environment.queryBuilder
    builder.target = QueryBuilderModel.Target(connectionID: profile.id, database: "d", collection: "c")
    builder.text = "{}"
    _ = await builder.save(name: "mine", folder: nil, global: false)
    _ = await builder.save(name: "shared", folder: nil, global: true)
    await environment.workspace.confirmDelete(profile.id)
    #expect(builder.savedQueries.map(\.name) == ["shared"])
}

@Test("saved-query matching and scope helpers", .spec("QRY-05"))
func savedQueryHelpers() {
    let namespace = MongoNamespace(database: "d", collection: "c")
    let id = UUID()
    let query = SavedQuery(
        name: "Monthly Revenue", folder: "Finance", scope: .collection(connectionID: id, namespace: namespace),
        text: "db.c.find()")
    #expect(query.matches("revenue fin") && query.matches("") && !query.matches("users"))
    #expect(query.applies(to: id, namespace: namespace) && !query.applies(to: UUID(), namespace: namespace))
    #expect(SavedQuery(name: "g", scope: .global, text: "").applies(to: nil, namespace: nil))
}

private struct FailingSavedQueries: SavedQueryStore {
    func all() async throws -> [SavedQuery] { throw FakeError("all") }
    func save(_ query: SavedQuery) async throws { throw FakeError("save") }
    func delete(_ id: UUID) async throws { throw FakeError("delete") }
    func deleteQueries(ofConnection connectionID: UUID) async throws { throw FakeError("deleteQueries") }
}

// QA F-M18-1: disconnecting left the Query Builder "Running…" until the time limit, then it blamed the query.
@Test("a run stops when its connection closes, and says why", .spec("QRY-09"), .timeLimit(.minutes(3)))
func runStopsOnDisconnect() async throws {
    let profile = ConnectionProfile(name: "Local", uri: "mongodb://h")
    let other = ConnectionProfile(name: "Other", uri: "mongodb://o")
    let connector = ScriptedDatabaseConnector()
    let workspace = WorkspaceModel(connections: [profile, other], connector: connector)
    let builder = QueryBuilderModel(workspace: workspace, store: InMemorySavedQueries())
    await workspace.connect(other.id)
    builder.target = .init(connectionID: profile.id, database: shop)
    await builder.loadTargetLists()
    builder.text = "db.orders.find({})"
    connector.holdNextFind()
    builder.run()
    try await waitWhile { !connector.isHoldingFind }
    await workspace.disconnect(other.id)  // another connection: the run goes on
    #expect(builder.isRunning)
    await workspace.disconnect(profile.id)
    #expect(!builder.isRunning)
    #expect(builder.result.problem?.title == "“Local” was disconnected")
    // Still said once the cancelled run has unwound (QA review R2: it then read "Cancelled" or the pool's error).
    connector.releaseFind()
    await builder.runsFinished()
    #expect(builder.result.problem?.title == "“Local” was disconnected")
}

// QA F-M11-1, F-M11-3: Save quietly rescoped nothing (a users count saved under orders); the list ignored the
// collection named in the text.
@Test("Save keeps a query to its collection, and the list follows the collection the text names", .spec("QRY-05"))
func savedQueryCollections() async throws {
    let (builder, _, id) = makeBuilder()
    builder.target = .init(connectionID: id, database: shop)
    builder.text = "db.orders.find({ status: 'refunded' })"
    let saved = try #require(await builder.save(name: "Refunded orders", folder: nil, global: false))
    builder.newQuery()
    builder.text = "db.orders.countDocuments({})"
    #expect(builder.visibleSavedQueries.map(\.id) == [saved.id])  // "Named in Query": orders, from the text
    builder.text = "db.users.countDocuments({})"
    #expect(builder.visibleSavedQueries.isEmpty)
    builder.text = "db.orders.deleteMany({})"  // a write still names orders (it emptied the list)
    #expect(builder.visibleSavedQueries.map(\.id) == [saved.id])

    builder.open(saved)
    builder.text = "db.users.countDocuments({})"
    #expect(!(await builder.saveChanges()))
    #expect(builder.problem?.title == "“Refunded orders” is saved for orders")
    builder.text = "db.orders.countDocuments({ status: 'refunded' })"
    #expect(await builder.saveChanges())
}

// QA F-M11-2: saved queries couldn't be renamed or moved, and Delete took one at once.
@Test("a saved query can be renamed and moved, and is deleted only once confirmed", .spec("QRY-05"))
func renameAndDeleteSavedQuery() async throws {
    let (builder, _, id) = makeBuilder()
    builder.target = .init(connectionID: id, database: shop, collection: "orders")
    builder.text = "{ status: 'paid' }"
    let saved = try #require(await builder.save(name: "Paid", folder: nil, global: false))
    await builder.rename(saved.id, to: "  Paid orders ", folder: "Finance")
    #expect(builder.current?.name == "Paid orders" && builder.current?.folder == "Finance")
    builder.deleting = builder.current
    #expect(builder.visibleSavedQueries.count == 1)  // asked, not yet deleted
    // The dialog dismisses (clearing `deleting`) before its Delete runs, with the query it showed (QA review R1).
    let asked = try #require(builder.deleting)
    builder.deleting = nil
    await builder.confirmDelete(asked)
    #expect(builder.visibleSavedQueries.isEmpty && builder.current == nil && builder.deleting == nil)
}
