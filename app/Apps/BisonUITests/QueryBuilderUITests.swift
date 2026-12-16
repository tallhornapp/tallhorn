import BisonAXID
import XCTest

/// The Query Builder: pick where to run, write a query, run it, save it and reopen it.
// spec: QRY-09, QRY-05
@MainActor
final class QueryBuilderUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func choose(_ picker: String, _ title: String) {
        let popUp = app.popUpButtons[picker]
        XCTAssertTrue(popUp.waitForExistence(timeout: 5))
        XCTAssertTrue(popUp.waitForEnabled(timeout: 5))
        popUp.click()
        app.menuItems[title].click()
    }

    // spec: QRY-09, QRY-05
    func testWritingRunningSavingAndReopeningAQuery() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let row = any(AXID.Sidebar.queryBuilder)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertTrue(any(AXID.QueryBuilder.view).waitForExistence(timeout: 5))

        choose(AXID.QueryBuilder.connection, "Sample")
        choose(AXID.QueryBuilder.database, "qa_shop")

        let editor = app.textViews[AXID.QueryBuilder.editor]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        // Return inserts a newline in the builder; ⌘↩ runs.
        editor.typeText("db.orders.countDocuments(\r{ status: 'paid' })")
        editor.typeKey(.return, modifierFlags: .command)
        let status = app.staticTexts[AXID.QueryBuilder.status]
        XCTAssertTrue(waitFor(status, containing: "48"), status.label)

        app.buttons[AXID.QueryBuilder.save].click()
        let name = app.textFields[AXID.QueryBuilder.saveName]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Paid orders")
        app.buttons[AXID.QueryBuilder.confirmSave].click()
        XCTAssertTrue(waitForDisappearance(of: name))

        // A write asks first (QRY-10); cancelling stops it without writing.
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("db.orders.deleteMany({})")
        editor.typeKey(.return, modifierFlags: .command)
        let confirmation = any(AXID.Confirm.sheet)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        app.buttons[AXID.Confirm.cancel].click()
        XCTAssertTrue(waitForDisappearance(of: confirmation))
        XCTAssertTrue(any(AXID.QueryBuilder.error).waitForExistence(timeout: 5))

        // The editor's text isn't the saved query's any more, so opening it asks to replace the text.
        app.buttons[AXID.QueryBuilder.saved].click()
        let saved = any(AXID.QueryBuilder.savedQuery("Paid orders"))
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        saved.click()
        // The alert's button; the window also holds a hidden "Replace" menu item.
        let replace = app.sheets.buttons["Replace"]
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        replace.click()
        XCTAssertTrue(waitFor(editor, containing: "countDocuments"))

        // Nothing was deleted.
        editor.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(waitFor(status, containing: "48"), status.label)
    }

    private func waitFor(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}

extension XCUIElement {
    fileprivate func waitForEnabled(timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: self)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
