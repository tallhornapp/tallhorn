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

@testable import BisonFeatures
@testable import BisonUI

private let orders = MongoNamespace(database: "qa_shop", collection: "orders")

@Test("a wide page keeps its first 500 fields as columns and counts the rest", .spec("DOC-01"))
func gridColumnCap() throws {
    // QA F-M5-5: field 501 and on were dropped silently.
    let fields = (0..<502).map { ("f\($0)", BSONValue.int32(Int32($0))) }
    let grid = DocumentGrid.build(from: [try BSONDocument([("_id", 1)] + fields)], revision: 1)
    #expect(grid.columns.count == 500)
    #expect(grid.omittedColumnCount == 3)
    #expect(DocumentGrid.build(from: [["_id": 1, "a": 1]], revision: 1).omittedColumnCount == 0)
}

@Test("a document whose _id is an object is titled by it in the tree", .spec("DOC-02"))
func objectIDTitle() {
    // QA F-M5-12: "{ 2 fields }".
    #expect(DocumentTreeSource.title(.document(["a": 1, "b": "x"])) == "{ a: 1, b: \"x\" }")
    #expect(DocumentTreeSource.title(.int32(7)) == "7")
}

@Test("Go to Page takes only a page that exists", .spec("DOC-04"))
func goToPageNumbers() {
    #expect(GoToPageView.page("3", of: 5) == 3)
    #expect(GoToPageView.page(" 2 ", of: nil) == 2)
    #expect(GoToPageView.page("6", of: 5) == nil)
    #expect(GoToPageView.page("0", of: nil) == nil)
    #expect(GoToPageView.page("x", of: 5) == nil)
}

@Test("every status line writes a duration the same way", .spec("DOC-09", "QRY-09"))
func durationsAgree() {
    // QA F-M22-1: "0 ms" in the Query Builder, "< 1 ms" in Documents.
    let english = Locale(identifier: "en_US")
    #expect(ElapsedTime.format(.microseconds(300)) == "< 1 ms")
    #expect(QueryBuilderModel.format(.microseconds(300)) == "< 1 ms")
    #expect(ElapsedTime.format(.milliseconds(18)) == "18 ms")
    #expect(ElapsedTime.format(.milliseconds(2_400), locale: english) == "2.4 s")
    #expect(DocumentsView.format(.milliseconds(2_400), locale: english) == "2.4 s")
}

@MainActor
@Test(
    "the status bar says why a Count failed, offers it again, and the query bar flags text not run yet",
    .spec("DOC-05", "QRY-01"), .timeLimit(.minutes(3)))
func countFailureAndNotRun() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: orders, client: client, clock: TestClock())
    model.draft.filter = "{ status: 'paid' }"
    await model.run()
    connector.failCount(with: Problem(title: "The query took too long", message: "The server stopped it."))
    await model.count()
    let grid = DocumentGrid.build(from: model.lastPage?.documents ?? [], revision: model.revision)
    let host = await hostView(
        DocumentsView(model: model, initialGrid: grid), size: CGSize(width: 900, height: 360), appearance: .light)
    // QA F-M5-9: the reason was only a tooltip on a plain Count button.
    #expect(hostedElement(AXID.Query.countProblem, in: host)?.text == "The query took too long")
    #expect(hostedElement(AXID.Query.count, in: host)?.label == "Count Again")
    #expect(hostedElement(AXID.Query.notRun, in: host) == nil)
    model.draft.filter = "{ status: 'new' }"
    await settle(host)
    #expect(hostedElement(AXID.Query.notRun, in: host)?.text == "Not Run")
}

@MainActor
@Test(
    "Go to Page: the field takes a page number, Go stays off until it's a page there is, and Go reads it",
    .spec("DOC-04"), .timeLimit(.minutes(3)))
func goToPageField() async throws {
    let connector = ScriptedDatabaseConnector()
    let client = try await connector.connect(to: ConnectionProfile(name: "x", uri: "mongodb://h"))
    let model = DocumentsModel(namespace: orders, client: client, clock: TestClock())
    await model.run()
    let pages = try #require(model.pageCount)
    let host = await hostView(GoToPageView(model: model), size: CGSize(width: 260, height: 60))
    #expect(shows("of \(pages)", in: host))
    #expect(hostedElement(AXID.Documents.goToPage, in: host)?.isEnabled == false)
    typeText("\(pages + 1)", into: AXID.Documents.goToPageField, in: host)
    await settle(host)
    #expect(hostedElement(AXID.Documents.goToPage, in: host)?.isEnabled == false)  // past the last page
    let field = try #require(typeText("", into: AXID.Documents.goToPageField, in: host))
    field.string = ""
    field.insertText("2", replacementRange: NSRange(location: 0, length: 0))
    await settle(host)
    #expect(press(AXID.Documents.goToPage, in: host))
    try await waitWhile { model.pageNumber != 2 }
    #expect(connector.calls.finds.last?.skip == 50)
}
