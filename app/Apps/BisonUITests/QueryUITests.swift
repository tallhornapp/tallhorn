import BisonAXID
import XCTest

/// Query bar, counts, result views and history.
// spec: QRY-01, QRY-02, QRY-04, DOC-02, DOC-03, DOC-05
@MainActor
final class QueryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    private func openOrders() -> MainWindowPage {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.connection("Sample").waitForExistence(timeout: 10))
        page.expand(page.connection("Sample"))
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
        page.expand(page.database("qa_shop"))
        XCTAssertTrue(page.collection("qa_shop", "orders").waitForExistence(timeout: 5))
        page.collection("qa_shop", "orders").click()
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~240"))
        return page
    }

    // spec: QRY-01, DOC-05, QRY-04
    func testFilteringCountingAndHistory() {
        let page = openOrders()
        let filter = app.textViews[AXID.Query.field("filter")]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.click()
        filter.typeText("{status: 'paid'}\r")
        XCTAssertTrue(page.waitForStatus(prefix: "1–48"), page.documentsStatus.label)

        let count = app.buttons[AXID.Query.count]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        count.click()
        XCTAssertTrue(page.waitForLabel(of: app.staticTexts[AXID.Query.count], containing: "48 matches"))

        app.buttons[AXID.History.button].click()
        XCTAssertTrue(app.descendants(matching: .any)[AXID.History.panel].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.descendants(matching: .any)[AXID.History.entry("{status: 'paid'}")].waitForExistence(timeout: 5))
    }

    // spec: QRY-02
    func testAParseErrorIsShownAndNothingRuns() {
        let page = openOrders()
        let filter = app.textViews[AXID.Query.field("filter")]
        filter.click()
        filter.typeText("{status: }\r")
        XCTAssertTrue(app.descendants(matching: .any)[AXID.Query.error].waitForExistence(timeout: 5))
        XCTAssertTrue(
            page.documentsStatus.label.hasPrefix("1–50")
                || (page.documentsStatus.value as? String ?? "").hasPrefix("1–50"))
    }

    // spec: DOC-02, DOC-03
    func testResultsSwitchBetweenTableTreeAndJSON() {
        _ = openOrders()
        let modes = app.radioGroups[AXID.Documents.viewMode]
        XCTAssertTrue(modes.waitForExistence(timeout: 5))
        modes.radioButtons["Tree"].click()
        XCTAssertTrue(app.outlines.firstMatch.waitForExistence(timeout: 5))
        modes.radioButtons["JSON"].click()
        let json = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "$oid")).firstMatch
        XCTAssertTrue(json.waitForExistence(timeout: 5))
        modes.radioButtons["Table"].click()
        XCTAssertTrue(app.tables.firstMatch.waitForExistence(timeout: 5))
    }
}
