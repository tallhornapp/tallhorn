import BSONCore
import BisonDomain
import BisonDriver
import BisonFeatures
import BisonTestSupport
import Foundation
import SnapshotTesting
import SuiteCore
import SuiteDesign
import SuiteEditor
import SuiteTestSupport
import SuiteUI
import SwiftUI
import Testing

@testable import BisonUI

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
private func documentsModel(draft: QueryDraft = QueryDraft()) async throws -> (
    DocumentsModel, ScriptedDatabaseConnector
) {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: orders, client: client, draft: draft, clock: TestClock())
    await model.run()
    return (model, connector)
}

@MainActor
private func snapshot(
    _ view: some View, _ name: String, _ appearance: SnapshotAppearance = .light, size: CGSize,
    testName: String = #function
) {
    assertHostedSnapshot(
        of: view, size: size, appearance: appearance, as: .image(precision: 0.99, perceptualPrecision: 0.98),
        named: "\(name)-\(appearance.rawValue)", testName: testName)
}

// MARK: - Tree and JSON sources

@Test("the tree source walks documents, sub-documents and arrays lazily", .spec("DOC-02"))
func treeSource() throws {
    let documents: [BSONDocument] = [
        [
            "_id": 1, "name": "Ann", "address": .document(["city": "Kyiv", "zip": "01001"]),
            "tags": .array(BSONDocument(array: ["a", "b"])),
        ],
        ["name": "No id"],
    ]
    let source = DocumentTreeSource(documents: documents, revision: 3)
    #expect(source.revision == 3)
    #expect(source.numberOfChildren(of: .root) == 2)
    let roots = source.children(of: .root, in: 0..<2)
    #expect(roots.map(\.key) == ["1", "#2"])
    #expect(roots[0].isExpandable && roots[0].typeName == "Document")

    let first = TreePath(["0"])
    #expect(source.numberOfChildren(of: first) == 4)
    let fields = source.children(of: first, in: 0..<4)
    #expect(fields.map(\.key) == ["_id", "name", "address", "tags"])
    #expect(fields[2].isExpandable && fields[1].kind == .string && !fields[1].isExpandable)
    let address = first.appending(fields[2].id)
    #expect(source.children(of: address, in: 0..<2).map(\.key) == ["city", "zip"])
    #expect(source.numberOfChildren(of: address) == 2)
    let tags = first.appending(fields[3].id)
    #expect(source.children(of: tags, in: 1..<2).first?.key == "1")
    #expect(source.children(of: tags, in: 5..<6).isEmpty)
    #expect(source.numberOfChildren(of: first.appending(fields[1].id)) == 0)
    #expect(source.children(of: first.appending(fields[1].id), in: 0..<1).isEmpty)

    #expect(source.copyText(at: address.appending("0:city")) == #""Kyiv""#)
    #expect(source.copyText(at: address)?.contains(#""zip" : "01001""#) == true)
    #expect(source.value(at: TreePath(["9"])) == nil)
    #expect(source.value(at: first.appending("bad")) == nil)
    #expect(source.value(at: first.appending("1:name").appending("0:x")) == nil)
    #expect(source.copyText(at: TreePath(["7"])) == nil)
}

@Test("the JSON view text is the page as EJSON, a field per line, with ordered highlights", .spec("DOC-03"))
func jsonContent() async throws {
    let documents: [BSONDocument] = [
        ["_id": .int64(5), "ok": true, "n": .null], ["_id": .int64(6), "tags": .array(["0": "a", "1": "b"])],
    ]
    let relaxed = DocumentJSON.build(documents, canonical: false, revision: 1)
    #expect(
        relaxed.text == """
            [
              {
                "_id": 5,
                "ok": true,
                "n": null
              },
              {
                "_id": 6,
                "tags": ["a", "b"]
              }
            ]
            """)
    let canonical = await DocumentJSON.make(documents, canonical: true, revision: 1)
    #expect(canonical.text.contains(#""_id": { "$numberLong": "5" }"#))
    // Indenting changes only whitespace: each canonical document still reads back exactly.
    let second = canonical.text.split(separator: "},\n  {", maxSplits: 1)[1].dropLast(2)
    #expect(try EJSONText.document(from: "{" + second).bytes == documents[1].bytes)
    #expect(canonical.identity == relaxed.identity)  // switching modes keeps a big page unfolded
    let starts = relaxed.highlights.map(\.range.location)
    #expect(starts == starts.sorted())
    #expect(relaxed.highlights.contains { $0.style == .key })
    #expect(relaxed.highlights.contains { $0.style == .value(.boolean) })
    #expect(DocumentJSON.build([], canonical: false, revision: 0).text == "[]")
}

// MARK: - Query bar

@Test("lexer tokens map to syntax roles and completion items to suggestions", .spec("QRY-02", "QRY-03"))
func queryBarMappings() {
    let tokens = QueryBar.highlight("{ a: 'x', $gt: 1, b: true, c: ObjectId('0'), d: /r/i, e: foo } // c\n@")
    let roles = Set(tokens.map(\.role))
    #expect(
        roles.isSuperset(of: [
            .punctuation, .key, .string, .operatorKey, .number, .keyword, .function, .regex, .comment, .plain, .invalid,
        ]))
    let kinds: [CompletionItem.Kind] = [.field, .operator, .constructor, .value, .keyword]
    let symbols = kinds.map { kind in
        QueryBar.suggestion(
            CompletionItem(label: "x", insertText: "x", kind: kind, detail: "d", replacementRange: 0..<1)
        ).symbolName
    }
    #expect(Set(symbols).count == 5)
}

@MainActor
@Test(
    "the query bar with options, an error and history", .tags(.snapshot), .spec("QRY-01", "QRY-02"),
    arguments: SnapshotAppearance.allCases)
func queryBarStates(appearance: SnapshotAppearance) async throws {
    let (model, _) = try await documentsModel(
        draft: QueryDraft(filter: "{ status: }", projection: "{ total: 1 }", sort: "{ _id: -1 }", limit: "100"))
    await model.run()  // the filter doesn't parse
    let history = QueryHistoryModel(connectionID: UUID(), namespace: orders, store: InMemoryQueryHistory())
    snapshot(QueryBar(model: model, history: history), "bar", appearance, size: CGSize(width: 820, height: 150))
    #expect(model.error(for: .filter) != nil)
}

// MARK: - History and result views

@MainActor
@Test("the history list: empty, entries and no matches", .tags(.snapshot), .spec("QRY-04"))
func historyList() async throws {
    let store = InMemoryQueryHistory()
    let model = QueryHistoryModel(connectionID: UUID(), namespace: orders, store: store, clock: TestClock())
    snapshot(QueryHistoryView(model: model) { _ in }, "empty", size: CGSize(width: 440, height: 360))
    let connection = model.connectionID
    await model.record(
        .find(
            connectionID: connection, namespace: orders, filter: "{ status: 'paid' }", projection: "{ total: 1 }",
            sort: "{ _id: -1 }", limit: "10", skip: "5", duration: .milliseconds(12), resultCount: 48))
    await model.record(.find(connectionID: connection, namespace: orders, filter: ""))
    if let pinned = model.entries.value?.last { await model.setPinned(true, for: pinned.id) }
    await model.reload()
    snapshot(QueryHistoryView(model: model) { _ in }, "entries", size: CGSize(width: 440, height: 360))
    #expect(model.entries.value?.count == 2)
}

@MainActor
@Test("results as a tree and as JSON, with a filtered count", .tags(.snapshot), .spec("DOC-02", "DOC-03", "DOC-05"))
func resultModes() async throws {
    let (model, _) = try await documentsModel(draft: QueryDraft(filter: "{ status: 'paid' }", limit: "2"))
    model.viewMode = .tree
    snapshot(DocumentsView(model: model), "tree", size: CGSize(width: 820, height: 360))
    await model.count()
    model.viewMode = .json
    // The view builds its JSON in a task; prebuild it as the view would so the snapshot doesn't race that task.
    let documents = model.lastPage?.documents ?? []
    let relaxed = await DocumentsView.jsonContent(documents, canonical: false, page: model.revision, after: .empty)
    snapshot(DocumentsView(model: model, initialJSON: relaxed), "json", size: CGSize(width: 820, height: 360))
    model.showsCanonicalJSON = true
    let canonical = await DocumentsView.jsonContent(documents, canonical: true, page: model.revision, after: relaxed)
    snapshot(
        DocumentsView(model: model, initialJSON: canonical), "jsonCanonical", size: CGSize(width: 820, height: 360))
    #expect(model.matchCount.value == 48)
}

@MainActor
@Test("the Canonical switch shows (and copies) canonical Extended JSON of the same page", .spec("DOC-03", "DOC-06"))
func canonicalSwitchRerenders() async throws {
    let (model, _) = try await documentsModel(draft: QueryDraft(limit: "1"))
    let documents = model.lastPage?.documents ?? []
    let controller = CodeTextController()
    controller.ignoresOlderRevisions = true
    let relaxed = await DocumentsView.jsonContent(documents, canonical: false, page: model.revision, after: .empty)
    controller.apply(relaxed)
    #expect(controller.textView.string == relaxed.text && !relaxed.text.contains(#""$numberLong""#))
    let canonical = await DocumentsView.jsonContent(documents, canonical: true, page: model.revision, after: relaxed)
    #expect(canonical.revision != relaxed.revision && canonical.identity == relaxed.identity)
    controller.apply(canonical)
    #expect(controller.textView.string == canonical.text && canonical.text.contains(#""$numberLong""#))
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    controller.pasteboard = pasteboard
    controller.textView.selectAll(nil)
    controller.textView.copy(nil)
    #expect(pasteboard.string(forType: .string) == canonical.text)
    // And back to relaxed: a newer revision again, so it shows.
    let back = await DocumentsView.jsonContent(documents, canonical: false, page: model.revision, after: canonical)
    controller.apply(back)
    #expect(controller.textView.string == relaxed.text)
}

@Test("a history entry reads as the filter, then each option with its label", .spec("QRY-04"))
func historySummary() {
    let full = QueryHistoryEntry.find(
        connectionID: UUID(), namespace: orders, filter: "{ status: 'paid' }", projection: "{ total: 1 }",
        sort: "{ _id: -1 }", limit: "10", skip: "5")
    #expect(
        HistoryRow.summary(of: full)
            == "{ status: 'paid' }  sort { _id: -1 }  project { total: 1 }  limit 10  skip 5")
    #expect(HistoryRow.summary(of: .find(connectionID: UUID(), namespace: orders, filter: "")) == "{}")
}

@MainActor
@Test("the production bar", .tags(.snapshot), .spec("CONN-08"), arguments: SnapshotAppearance.allCases)
func environmentBar(appearance: SnapshotAppearance) {
    let profile = ConnectionProfile(name: "Prod", uri: "mongodb://p", environment: .production)
    let view = VStack(spacing: 0) {
        EnvironmentBar(profile: profile)
        EnvironmentBar(profile: nil)
        Spacer()
    }
    snapshot(view, "environmentBar", appearance, size: CGSize(width: 640, height: 20))
}

/// A history whose writes fail (a locked or full database).
private struct UnwritableHistory: QueryHistoryStore {
    func record(_ entry: QueryHistoryEntry) async throws -> QueryHistoryEntry { throw FakeError("read-only database") }
    func entries(connection: UUID, namespace: MongoNamespace, search: String, limit: Int) async throws
        -> [QueryHistoryEntry]
    { [] }
    func setPinned(_ isPinned: Bool, id: UUID) async throws { throw FakeError("read-only database") }
    func delete(_ id: UUID) async throws { throw FakeError("read-only database") }
    func clear(connection: UUID, namespace: MongoNamespace?, includingPinned: Bool) async throws {}
}

@MainActor
@Test("a history change that can't be saved says so under the list", .tags(.snapshot), .spec("QRY-04"))
func historyActionProblem() async throws {
    let model = QueryHistoryModel(
        connectionID: UUID(), namespace: orders, store: UnwritableHistory(), clock: TestClock())
    await model.setPinned(true, for: UUID())
    #expect(model.actionProblem != nil)
    snapshot(QueryHistoryView(model: model) { _ in }, "actionProblem", size: CGSize(width: 440, height: 360))
}
