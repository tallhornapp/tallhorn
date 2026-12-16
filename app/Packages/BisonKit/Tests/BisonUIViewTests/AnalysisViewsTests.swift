import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteTestSupport
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import BisonUI

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func snapshot(_ view: some View, _ name: String, size: CGSize, testName: String = #function) {
    assertHostedSnapshot(
        of: view, size: size, appearance: .light, as: .image(precision: 0.99, perceptualPrecision: 0.98), named: name,
        testName: testName)
}

@MainActor
@Test("indexes list, explain card and export sheet", .tags(.snapshot), .spec("IDX-01", "EXP-01", "IO-01"))
func analysisViews() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    _ = try await client.createIndex(keys: ["status": 1, "createdAt": -1], options: ["name": "status_created"], in: ns)
    _ = try await client.createIndex(keys: ["userEmail": 1], options: ["unique": true, "hidden": true], in: ns)
    let indexes = IndexesModel(namespace: ns, client: client)
    await indexes.refresh()
    snapshot(IndexesView(model: indexes), "indexes", size: CGSize(width: 820, height: 260))

    snapshot(ExplainCard(summary: .sortedTopTwenty).padding(), "explainGood", size: CGSize(width: 760, height: 520))
    snapshot(ExplainCard(summary: .collectionScan).padding(), "explainPoor", size: CGSize(width: 760, height: 380))

    let documents = DocumentsModel(namespace: ns, client: client, clock: TestClock())
    await documents.run()
    let explain = documents.makeExplain()
    await explain.explain(documents.applied)
    snapshot(ExplainSheet(model: explain) {}, "explainSheet", size: ExplainSheet.size)

    let export = documents.makeExport()
    snapshot(ExportSheet(model: export) {}, "export", size: CGSize(width: 520, height: 300))
    export.options.format = .csv
    await export.loadColumns()
    snapshot(ExportSheet(model: export) {}, "exportCSV", size: CGSize(width: 520, height: 520))
}

@MainActor
private func indexesModel(_ connector: ScriptedDatabaseConnector = ScriptedDatabaseConnector()) async throws
    -> IndexesModel
{
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    _ = try await client.createIndex(keys: ["userEmail": 1], options: ["unique": true, "hidden": true], in: ns)
    let model = IndexesModel(namespace: ns, client: client)
    await model.refresh()
    return model
}

@MainActor
@Test("indexes: a failed listing offers Try Again; write problems show as a banner", .tags(.snapshot), .spec("IDX-01"))
func indexesFailedAndProblem() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.failListIndexes(
        with: Problem(
            title: "Not authorized", message: "listIndexes denied", recoverySuggestion: "Ask for the read role."))
    let failed = try await indexesModel(connector)
    #expect(failed.indexes.problem?.title == "Not authorized")
    snapshot(IndexesView(model: failed), "indexesFailed", size: CGSize(width: 640, height: 280))

    let model = try await indexesModel()
    model.gate.problem = Problem(title: "Couldn't drop the index", message: "The server refused.")
    snapshot(IndexesView(model: model), "indexesProblem", size: CGSize(width: 640, height: 220))
}

@MainActor
@Test("dropping an index asks first; hide and drop aren't offered for _id_", .tags(.snapshot), .spec("IDX-02"))
func indexesDropAndMenu() async throws {
    let model = try await indexesModel()
    let hidden = try #require(model.sortedIndexes.first { $0.name != "_id_" })
    #expect(hidden.isHidden)
    await model.drop(hidden)
    #expect(model.gate.pending?.summary.isDestructive == true)  // held for confirmation
    snapshot(IndexesView(model: model), "indexesConfirmDrop", size: CGSize(width: 640, height: 220))

    let id = try #require(model.sortedIndexes.first { $0.name == "_id_" })
    #expect(model.canModify(hidden) && !model.canModify(id))
    let view = IndexesView(model: model)
    snapshot(VStack { view.indexMenu(for: [hidden.id]) }.padding(), "menuHidden", size: CGSize(width: 240, height: 90))
    // Nothing to offer for _id_: the menu is empty.
    snapshot(VStack { view.indexMenu(for: [id.id]) }.padding(), "menuID", size: CGSize(width: 240, height: 40))
}

@MainActor
@Test("the Create Index form, its issues, and JSON mode with a parse error", .tags(.snapshot), .spec("IDX-02"))
func indexCreateSheet() async throws {
    let model = try await indexesModel()
    model.beginCreate(
        IndexDraft(
            keys: [.init(field: "status"), .init(field: "createdAt", kind: .descending)], name: "status_created",
            isUnique: true, expireAfterSeconds: 3_600, partialFilterText: "{ status: 'paid' }"))
    snapshot(IndexCreateSheet(model: model), "form", size: CGSize(width: 560, height: 620))

    model.draft = IndexDraft()
    #expect(!(await model.submitDraft()))
    #expect(!model.draftIssues.isEmpty)
    snapshot(IndexCreateSheet(model: model), "formIssues", size: CGSize(width: 560, height: 520))

    model.setDraftJSONMode(true)
    model.draftJSON = "{ keys: "
    #expect(!model.setDraftJSONMode(false))
    snapshot(IndexCreateSheet(model: model), "jsonError", size: CGSize(width: 560, height: 420))
}

@MainActor
@Test("explain: raw output, a failure, and explaining in progress", .tags(.snapshot), .spec("EXP-01"))
func explainSheetStates() async throws {
    let connector = ScriptedDatabaseConnector()
    connector.setExplainResult(["queryPlanner": ["winningPlan": ["stage": "COLLSCAN"]], "ok": 1])
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let explain = ExplainModel(namespace: ns, client: client)
    await explain.explain(.find(FindQuery()))
    #expect(explain.rawJSON.contains("COLLSCAN"))
    snapshot(ExplainSheet(model: explain, showsRaw: true) {}, "raw", size: ExplainSheet.size)

    connector.failExplain(with: Problem(title: "Explain failed", message: "Unknown operator $foo."))
    await explain.rerun()
    #expect(explain.summary.problem?.title == "Explain failed")
    snapshot(ExplainSheet(model: explain) {}, "failed", size: ExplainSheet.size)

    connector.failExplain(with: nil)
    connector.holdNextExplain()
    let running = Task { await explain.rerun() }
    try await waitWhile { !connector.isHoldingExplain }
    #expect(explain.isRunning)
    snapshot(ExplainSheet(model: explain) {}, "running", size: ExplainSheet.size)
    connector.releaseExplain()
    await running.value
}

@MainActor
@Test("export: progress, done, failed and cancelled; CSV columns that couldn't load", .tags(.snapshot), .spec("IO-01"))
func exportSheetStates() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bison-export-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    func makeModel(_ format: ExportFormat = .ndjson) -> ExportModel {
        let model = ExportModel(
            client: client, namespace: ns, options: ExportOptions(format: format), batchSize: 10, clock: TestClock())
        model.temporaryDirectory = directory
        return model
    }
    let size = CGSize(width: 520, height: 330)

    connector.holdNextStream(afterBatches: 1)
    let running = makeModel()
    running.start(to: directory.appendingPathComponent("orders.ndjson"))
    while !connector.isHoldingStream { await Task.yield() }
    #expect(running.state.isRunning)
    snapshot(ExportSheet(model: running) {}, "running", size: size)
    running.cancel()
    await running.waitUntilFinished()
    #expect(running.state == .cancelled)
    snapshot(ExportSheet(model: running) {}, "cancelled", size: size)

    let finished = makeModel()
    finished.start(to: directory.appendingPathComponent("orders.ndjson"))
    await finished.waitUntilFinished()
    guard case .finished = finished.state else {
        Issue.record("expected finished, got \(finished.state)")
        return
    }
    snapshot(ExportSheet(model: finished) {}, "finished", size: size)

    connector.failStream(with: Problem(title: "Lost connection to the server", message: "The network went away."))
    let failed = makeModel()
    failed.start(to: directory.appendingPathComponent("failed.ndjson"))
    await failed.waitUntilFinished()
    #expect(failed.state.isRunning == false)
    snapshot(ExportSheet(model: failed) {}, "failed", size: size)

    connector.failSample(with: Problem(title: "Couldn't sample the collection", message: "denied"))
    let csv = makeModel(.csv)
    await csv.loadColumns()
    #expect(csv.availableColumns.problem != nil && !csv.canStart)
    snapshot(ExportSheet(model: csv) {}, "csvColumnsFailed", size: CGSize(width: 520, height: 360))
}

@Test("the save panel offers the file type of each export format", .spec("IO-01"))
func exportContentTypes() {
    #expect(ExportSheet.contentType(for: .csv) == .commaSeparatedText)
    #expect(ExportSheet.contentType(for: .jsonArray) == .json)
    #expect(ExportSheet.contentType(for: .ndjson).preferredFilenameExtension == "ndjson")
}

// MARK: - Create Index: confirmation and problems inside the form

extension NSView {
    fileprivate func descendants<T: NSView>(of type: T.Type) -> [T] {
        subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + $0.descendants(of: type) }
    }
}

@MainActor
@Test(
    "on production the Create Index form confirms on top of itself; the index list never asks behind it",
    .spec("IDX-02", "CONN-08"))
func createConfirmationBelongsToTheForm() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    _ = try await client.createIndex(keys: ["old": 1], options: ["name": "old_1"], in: ns)
    let model = IndexesModel(
        namespace: ns, client: client, connection: ConnectionSafetyFlags(environment: .production))
    await model.refresh()
    model.beginCreate(IndexDraft(keys: [.init(field: "a")]))
    _ = snapshotHost(IndexCreateSheet(model: model), size: CGSize(width: 560, height: 620), appearance: .light)
    #expect(!(await model.submitDraft()))
    let pending = try #require(model.gate.pending)
    #expect(pending.summary.confirmVerb == "Create Index")
    #expect(IndexCreateSheet.pendingWrite(of: model)?.id == pending.id)
    #expect(IndexesView.pendingWrite(of: model) == nil)

    model.cancelCreate()  // Cancel on the form: its confirmation goes with it, so nothing is created later
    #expect(IndexCreateSheet.pendingWrite(of: model) == nil && IndexesView.pendingWrite(of: model) == nil)
    #expect(!(await model.gate.confirm()))
    #expect(connector.calls.indexWrites.count == 1)  // only the index made for the setup

    // Without the form, the list asks (a drop).
    await model.drop(try #require(model.sortedIndexes.first { $0.name == "old_1" }))
    #expect(IndexesView.pendingWrite(of: model)?.id == model.gate.pending?.id)
    #expect(IndexCreateSheet.pendingWrite(of: model) == nil)
}

@MainActor
@Test(
    "a write the server refuses is explained inside the Create Index form", .tags(.snapshot), .spec("IDX-02"))
func createProblemInsideTheForm() async throws {
    let connector = ScriptedDatabaseConnector()
    let model = try await indexesModel(connector)
    model.beginCreate(IndexDraft(keys: [.init(field: "email")], isUnique: true))
    connector.failWrites(
        with: Problem(
            title: "The server returned an error",
            message: "Index build failed: E11000 duplicate key error collection: qa_shop.orders index: email_1",
            details: "MongoError(server, 11000)"))
    #expect(!(await model.submitDraft()))
    #expect(model.draft != nil && model.gate.problem?.title == "The server returned an error")
    snapshot(IndexCreateSheet(model: model), "writeProblem", size: CGSize(width: 560, height: 680))
}

@MainActor
@Test("the index JSON is plain text: quotes and dashes stay as typed", .spec("IDX-02"))
func indexJSONIsPlainText() async throws {
    let model = try await indexesModel()
    model.beginCreate(IndexDraft(keys: [.init(field: "a")]))
    #expect(model.setDraftJSONMode(true))
    let host = snapshotHost(IndexCreateSheet(model: model), size: CGSize(width: 560, height: 420), appearance: .light)
    let text = try #require(
        host.descendants(of: NSTextView.self).first { $0.accessibilityIdentifier() == AXID.Indexes.json })
    #expect(!text.isAutomaticQuoteSubstitutionEnabled && !text.isAutomaticDashSubstitutionEnabled)
    #expect(!text.isAutomaticTextReplacementEnabled && text.string == model.draftJSON)
    let typed = #"{ keys: { "a--b": 1 } }"#
    text.insertText(typed, replacementRange: NSRange(location: 0, length: (text.string as NSString).length))
    #expect(model.draftJSON == typed)
    #expect(model.setDraftJSONMode(false))
    #expect(model.draft?.keys.map(\.field) == ["a--b"])
}

@MainActor
@Test("the partial filter and collation are colored like the query bar and typed into the draft", .spec("IDX-02"))
func indexDocumentFieldsAreColored() async throws {
    let model = try await indexesModel()
    model.beginCreate(IndexDraft(keys: [.init(field: "a")]))
    let host = snapshotHost(IndexCreateSheet(model: model), size: CGSize(width: 560, height: 620), appearance: .light)
    for (identifier, typed) in [
        (AXID.Indexes.partialFilter, "{ status: 'active' }"), (AXID.Indexes.collation, "{ locale: 'en' }"),
    ] {
        let text = try #require(
            host.descendants(of: NSTextView.self).first { $0.accessibilityIdentifier() == identifier }, "\(identifier)")
        #expect(!text.isAutomaticQuoteSubstitutionEnabled)
        text.insertText(typed, replacementRange: NSRange(location: 0, length: 0))
        let quote = (text.string as NSString).range(of: "'").location
        let color = text.textStorage?.attribute(.foregroundColor, at: quote, effectiveRange: nil) as? NSColor
        #expect(color != nil && color != NSColor.labelColor, "\(identifier) isn't colored")
    }
    #expect(model.draft?.partialFilterText == "{ status: 'active' }")
    #expect(model.draft?.collationText == "{ locale: 'en' }")
}

@MainActor
@Test("the Create Index sheet survives removing keys and its draft going away while it's on screen", .spec("IDX-02"))
func indexCreateSheetSurvivesDismissal() async throws {
    let model = try await indexesModel()
    model.beginCreate(IndexDraft(keys: [.init(field: "a"), .init(field: "b"), .init(field: "c")]))
    let host = snapshotHost(IndexCreateSheet(model: model), size: CGSize(width: 560, height: 620), appearance: .light)
    func render() {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
    }
    render()
    model.draft?.keys.removeFirst()  // the Remove button
    render()
    #expect(model.draft?.keys.map(\.field) == ["b", "c"])
    model.cancelCreate()  // Cancel: the draft is gone while the sheet still renders (this crashed)
    render()
    #expect(model.draft == nil)
    model.beginCreate(IndexDraft())
    model.setDraftJSONMode(true)
    render()
    model.cancelCreate()
    render()
    #expect(model.draftJSON == nil)
}

// MARK: - Explain summaries for the views

extension ExplainSummary {
    /// The top 20 of 20,000 matches sorted by a field no index covers: an index scan, a fetch, an in-memory sort.
    static var sortedTopTwenty: ExplainSummary {
        var summary = ExplainSummary()
        summary.access = .indexScan(
            name: "status_1_createdAt_-1", keyPattern: ["status": 1, "createdAt": -1], direction: .forward,
            isMultiKey: false)
        summary.indexesUsed = ["status_1_createdAt_-1"]
        summary.returned = 20
        summary.matched = 20
        summary.keysExamined = 20_000
        summary.docsExamined = 20_000
        summary.executionTimeMillis = 36
        summary.hasBlockingSort = true
        summary.rejectedPlanCount = 1
        summary.planStages = [
            PlanStage(name: "SORT", detail: "{total: -1}", returned: 20, ownMillis: 0, sortedBytes: 6_460),
            PlanStage(name: "FETCH", returned: 20_000, docsExamined: 20_000, ownMillis: 33),
            PlanStage(
                name: "IXSCAN", detail: "status_1_createdAt_-1", returned: 20_000, keysExamined: 20_000, ownMillis: 0),
        ]
        summary.verdict = .init(
            rating: .poor,
            reasons: [
                "Examines 1,000 keys or documents for each document returned",
                "Sorts in memory: no index supports the sort order",
            ])
        return summary
    }

    /// A filter no index supports, over 100,000 documents.
    static var collectionScan: ExplainSummary {
        var summary = ExplainSummary()
        summary.access = .collectionScan
        summary.returned = 998
        summary.matched = 998
        summary.keysExamined = 0
        summary.docsExamined = 100_000
        summary.executionTimeMillis = 52
        summary.planStages = [
            PlanStage(
                name: "COLLSCAN", detail: "{total: { $gt: 495 }}", returned: 998, docsExamined: 100_000, ownMillis: 44)
        ]
        summary.verdict = .init(rating: .poor, reasons: ["COLLSCAN over 100,000 documents to return 998"])
        return summary
    }
}
