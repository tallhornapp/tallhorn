import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

/// Indexes of `namespace` on a scripted server: `_id_` and a hidden unique `userEmail_1`.
@MainActor
private func indexes(
    _ connector: ScriptedDatabaseConnector, connection: ConnectionSafetyFlags = ConnectionSafetyFlags(),
    on namespace: MongoNamespace = ns
) async throws -> IndexesModel {
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    _ = try await client.createIndex(
        keys: ["userEmail": 1], options: ["unique": true, "hidden": true], in: namespace)
    let model = IndexesModel(namespace: namespace, client: client, connection: connection)
    await model.refresh()
    return model
}

@MainActor
@Test(
    "the index list's Refresh reloads it, Create Index… opens the form, and Try Again retries a failed listing",
    .spec("IDX-01", "IDX-02"), .timeLimit(.minutes(3)))
func indexListButtons() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await indexes(connector)
    let view = await hostView(IndexesView(model: model), size: CGSize(width: 820, height: 260), appearance: .light)
    let listed = connector.calls.listIndexes
    press(label: "Refresh", in: view)
    await yieldUntil { connector.calls.listIndexes != listed }
    try await waitUntil { model.indexes.value != nil }
    press(AXID.Indexes.create, in: view)
    #expect(model.draft != nil)
    model.cancelCreate()

    connector.failListIndexes(with: Problem(title: "Not authorized", message: "listIndexes denied"))
    await model.refresh()
    #expect(model.indexes.problem?.title == "Not authorized")
    let failed = await hostView(IndexesView(model: model), size: CGSize(width: 820, height: 260), appearance: .light)
    connector.failListIndexes(with: nil)
    press(label: "Try Again", in: failed)
    try await waitUntil { model.indexes.value?.count == 2 }
}

@MainActor
@Test(
    "an index's context menu unhides it, and asks before dropping it; _id_ offers nothing", .spec("IDX-02"),
    .timeLimit(.minutes(3)))
func indexContextMenu() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await indexes(connector)
    let view = await hostView(IndexesView(model: model), size: CGSize(width: 820, height: 260), appearance: .light)
    let menu = contextMenu(onText: "userEmail_1", in: view)
    #expect(titles(of: menu) == ["Unhide Index", "Drop Index…"])
    choose("Unhide Index", in: menu)
    // Changing what the planner may use is a write: it's confirmed like one.
    try await waitUntil { model.gate.pending != nil }
    #expect(model.gate.pending?.summary.isDestructive == false)
    await model.gate.confirm()
    try await waitUntil { model.sortedIndexes.first { $0.name == "userEmail_1" }?.isHidden == false }

    choose("Drop Index…", in: menu)
    try await waitUntil { model.gate.pending != nil }
    #expect(model.gate.pending?.summary.isDestructive == true)  // asks first: nothing is dropped yet
    #expect(model.sortedIndexes.contains { $0.name == "userEmail_1" })
    model.gate.cancel()

    #expect(titles(of: contextMenu(onText: "_id_", in: view)).isEmpty)
}

@MainActor
@Test(
    "the Create Index form adds and removes keys, takes the typed field, and creates the index", .spec("IDX-02"),
    .timeLimit(.minutes(3)))
func createIndexForm() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await indexes(connector)
    model.beginCreate(IndexDraft(keys: [.init(field: "status")]))
    let sheet = await hostView(
        IndexCreateSheet(model: model), size: CGSize(width: 560, height: 620), appearance: .light)
    press(label: "Add Key", in: sheet)
    #expect(model.draft?.keys.map(\.field) == ["status", ""])
    await settle(sheet)
    typeText("createdAt", intoTextFieldAt: 1, in: sheet)
    await settle(sheet)
    #expect(model.draft?.keys.map(\.field) == ["status", "createdAt"])
    press(label: "Remove", in: sheet)  // the first key's
    await settle(sheet)
    #expect(model.draft?.keys.map(\.field) == ["createdAt"])

    let written = connector.calls.indexWrites.count
    press(AXID.Indexes.confirmCreate, in: sheet)
    try await waitUntil { model.draft == nil && model.sortedIndexes.contains { $0.name == "createdAt_1" } }
    #expect(connector.calls.indexWrites.count == written + 1)
}

/// A collection only one test uses: the confirmation sheets it opens are told from other tests' by its name.
private func onlyNamespace() -> MongoNamespace {
    MongoNamespace(database: "qa_shop", collection: "only_\(UUID().uuidString.prefix(8))")
}

@MainActor
@Test(
    "on production, Create Index waits for the confirmation shown over the form; confirming there creates it",
    .spec("IDX-02", "CONN-08"), .timeLimit(.minutes(3)))
func productionCreateConfirmation() async throws {
    let connector = ScriptedDatabaseConnector()
    let namespace = onlyNamespace()
    let model = try await indexes(
        connector, connection: ConnectionSafetyFlags(environment: .production), on: namespace)
    model.beginCreate(IndexDraft(keys: [.init(field: "status")]))
    let before = openWindows()
    let form = await hostView(IndexCreateSheet(model: model), size: CGSize(width: 560, height: 620), appearance: .light)
    let written = connector.calls.indexWrites.count
    press(AXID.Indexes.confirmCreate, in: form)
    try await waitUntil { model.gate.pending != nil }
    #expect(connector.calls.indexWrites.count == written)  // nothing yet
    await settle(form)
    let sheet = try #require(
        presented(containing: AXID.Confirm.sheet, showing: namespace.description, since: before))
    press(AXID.Confirm.confirm, in: sheet)
    try await waitUntil { model.gate.pending == nil && model.draft == nil }
    #expect(connector.calls.indexWrites.count == written + 1)
    #expect(model.sortedIndexes.contains { $0.name == "status_1" })
}

@MainActor
@Test(
    "on production, dropping an index is confirmed by typing its name, and only then dropped",
    .spec("IDX-02", "CONN-08"), .timeLimit(.minutes(3)))
func productionDropNeedsTypedName() async throws {
    let connector = ScriptedDatabaseConnector()
    let namespace = onlyNamespace()
    let model = try await indexes(
        connector, connection: ConnectionSafetyFlags(environment: .production), on: namespace)
    let before = openWindows()
    let view = await hostView(IndexesView(model: model), size: CGSize(width: 820, height: 260), appearance: .light)
    choose("Drop Index…", in: contextMenu(onText: "userEmail_1", in: view))
    try await waitUntil { model.gate.pending != nil }
    let required = try #require(model.gate.pending?.requiredTyping)
    await settle(view)
    let sheet = try #require(
        presented(containing: AXID.Confirm.sheet, showing: namespace.description, since: before))
    #expect(hostedElement(AXID.Confirm.confirm, in: sheet)?.isEnabled == false)
    typeText(required, into: AXID.Confirm.typed, in: sheet)
    await settle(sheet)
    #expect(model.sortedIndexes.contains { $0.name == "userEmail_1" })  // typed, not yet confirmed
    press(AXID.Confirm.confirm, in: sheet)
    try await waitUntil { !model.sortedIndexes.contains { $0.name == "userEmail_1" } }
}

@MainActor
@Test("Explain Again runs the explain again", .spec("EXP-01"), .timeLimit(.minutes(3)))
func explainAgain() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.setExplainResult(["queryPlanner": ["winningPlan": ["stage": "COLLSCAN"]], "ok": 1])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let explain = ExplainModel(namespace: ns, client: client)
    await explain.explain(.find(FindQuery()))
    var closed = false
    let sheet = await hostView(
        ExplainSheet(model: explain) { closed = true }, size: CGSize(width: 640, height: 480), appearance: .light)
    press(label: "Explain Again", in: sheet)
    await yieldUntil { connector.calls.explains.count >= 2 }
    try await waitUntil { !explain.isRunning }
    press(label: "Done", in: sheet)
    #expect(closed)
}

@MainActor
@Test(
    "Explain names the stages it left out because they write, and says nothing when there are none",
    .spec("EXP-01", "AGG-03"), .timeLimit(.minutes(3)))
func explainNamesOmittedWriteStages() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let note = "$out isn't explained: Explain never writes."
    func sheet(explaining pipeline: [BSONDocument]) async -> NSView {
        let explain = ExplainModel(namespace: ns, client: client)
        await explain.explain(.aggregate(pipeline))
        return await hostView(ExplainSheet(model: explain) {}, size: ExplainSheet.size)
    }
    #expect(shows(note, in: await sheet(explaining: [["$match": ["status": "paid"]], ["$out": "paid"]])))
    #expect(!shows(note, in: await sheet(explaining: [["$match": ["status": "paid"]]])))
}

@MainActor
@Test(
    "the export sheet shows the query it's limited to, and not once the whole collection is chosen", .spec("IO-01"),
    .timeLimit(.minutes(3)))
func exportSheetShowsItsQuery() async throws {
    let connector = ScriptedDatabaseConnector(documents: [ns: [["_id": 1, "status": "paid"]]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let documents = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    documents.draft.filter = "{ status: 'paid' }"
    await documents.run()
    let export = documents.makeExport()
    let sheet = await hostView(ExportSheet(model: export) {}, size: CGSize(width: 520, height: 420))
    #expect(shows(#"{ status: "paid" }"#, in: sheet))
    #expect(popUps(in: sheet).contains { $0.value == "Matching the Query" })

    export.exportsWholeCollection = true
    await settle(sheet)
    #expect(!shows(#"{ status: "paid" }"#, in: sheet))
    #expect(popUps(in: sheet).contains { $0.value == "Whole Collection" })
}

@MainActor
@Test(
    "exporting a pipeline, whose size isn't known up front, shows progress without a total", .spec("IO-01"),
    .timeLimit(.minutes(3)))
func pipelineExportProgress() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bison-export-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let export = ExportModel(
        client: client, namespace: ns,
        options: ExportOptions(source: .pipeline([["$match": ["status": "paid"]]]), format: .ndjson), batchSize: 10,
        clock: TestClock())
    export.temporaryDirectory = directory
    connector.holdNextStream(afterBatches: 1)
    export.start(to: directory.appendingPathComponent("paid.ndjson"))
    await yieldUntil { connector.isHoldingStream }
    let sheet = await hostView(ExportSheet(model: export) {}, size: CGSize(width: 520, height: 330), appearance: .light)
    let progress = try #require(hostedElement(AXID.Export.progress, in: sheet))
    #expect(progress.label.hasPrefix("10 documents"))
    // Busy rather than a bar: there's no total to measure against.
    let roles = hostedElements(in: sheet).map(\.role)
    #expect(roles.contains(NSAccessibility.Role.busyIndicator.rawValue))
    #expect(!roles.contains(NSAccessibility.Role.progressIndicator.rawValue))
    export.cancel()
    await export.waitUntilFinished()
    #expect(export.state == .cancelled)
}

// MARK: - Explain card (EXP-01)

/// Whether VoiceOver reads `fragment` somewhere in `host`: the verdict banner and the number tiles are each one
/// element whose label or value joins their texts.
@MainActor
private func reads(_ fragment: String, in host: NSView) -> Bool {
    hostedElements(in: host).contains { $0.text.contains(fragment) || $0.label.contains(fragment) }
}

@MainActor
@Test(
    "the explain card leads with the verdict, then the numbers with what they mean, the index keys and the plan",
    .spec("EXP-01"), .timeLimit(.minutes(3)))
func explainCardReadsTopToBottom() async {
    let view = await hostView(ExplainCard(summary: .sortedTopTwenty).padding(), size: CGSize(width: 760, height: 560))
    #expect(reads("Inefficient plan", in: view))
    #expect(reads("Sorts in memory: no index supports the sort order", in: view))
    #expect(reads("\(1_000.formatted()) per document returned", in: view))
    #expect(reads("1 other plan was considered.", in: view))
    let labels = hostedElements(in: view).map(\.label)
    #expect(labels.contains { $0.contains("status ascending") && $0.contains("createdAt descending") })
    // Each stage reads as one element: its name, detail (with the sort's memory), counts and own time.
    let thousands = 20_000.formatted()
    #expect(
        labels.contains { $0.hasPrefix("SORT, {total: -1} · \(ExplainFormat.bytes(6_460)) in memory, Returned 20") })
    #expect(labels.contains { $0 == "FETCH, Returned \(thousands), Documents examined \(thousands), 33 ms" })
    #expect(
        labels.contains {
            $0 == "IXSCAN, status_1_createdAt_-1, Returned \(thousands), Keys examined \(thousands), <1 ms"
        })
}

@MainActor
@Test(
    "a collection scan says there's no index, and a count that examined nothing has no per-result ratio",
    .spec("EXP-01"), .timeLimit(.minutes(3)))
func explainCardForACollectionScan() async {
    let view = await hostView(ExplainCard(summary: .collectionScan).padding(), size: CGSize(width: 760, height: 420))
    #expect(reads("No index — reads every document", in: view))
    #expect(reads("100 per document returned", in: view))
    #expect(!reads("\(0.0.formatted(.number.precision(.fractionLength(1)))) per document returned", in: view))
    #expect(!reads("other plan", in: view))
    // A tile without a note reads as its title and value only (the blank line that evens the heights is silent).
    #expect(hostedElements(in: view).contains { $0.text == "Time, 52 ms" })
}

@Test("explain numbers: exact, under a millisecond for 0, one decimal for small ratios", .spec("EXP-01"))
func explainFormatting() {
    #expect(ExplainFormat.count(20_000) == 20_000.formatted() && ExplainFormat.count(nil) == "—")
    #expect(ExplainFormat.millis(0) == "<1 ms" && ExplainFormat.millis(nil) == "—")
    #expect(ExplainFormat.millis(1_250) == "\(1_250.formatted()) ms")
    #expect(
        ExplainFormat.perReturned(12, base: 12)
            == "\(1.0.formatted(.number.precision(.fractionLength(1)))) per document returned")
    #expect(ExplainFormat.perReturned(100_000, base: 998) == "100 per document returned")
    #expect(
        ExplainFormat.perReturned(40_000, base: 20_000, ofMatched: true)
            == "\(2.0.formatted(.number.precision(.fractionLength(1)))) per document matched")
    #expect(ExplainFormat.perReturned(0, base: 998) == nil)
    #expect(ExplainFormat.perReturned(50, base: 0) == "Nothing returned")
    #expect(ExplainFormat.perReturned(nil, base: 5) == nil)
}

// MARK: - Export columns (IO-01)

@MainActor
@Test(
    "CSV columns are chips: pressing one switches it, Select All and Deselect All switch them all", .spec("IO-01"),
    .timeLimit(.minutes(3)))
func exportColumnChips() async throws {
    let connector = ScriptedDatabaseConnector(documents: [ns: [["_id": 1, "name": "a", "total": 2]]])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let documents = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    await documents.run()
    let export = documents.makeExport()
    export.options.format = .csv
    await export.loadColumns()
    #expect(export.options.csvColumns == ["_id", "name", "total"])
    let sheet = await hostView(ExportSheet(model: export) {}, size: CGSize(width: 520, height: 560))
    press(label: "name", in: sheet)
    #expect(export.options.csvColumns == ["_id", "total"])
    await settle(sheet)
    #expect(shows("2 of 3 fields", in: sheet))
    press(label: "Deselect All", in: sheet)
    #expect(export.options.csvColumns.isEmpty)
    press(label: "Select All", in: sheet)
    #expect(export.options.csvColumns == ["_id", "name", "total"])
}
