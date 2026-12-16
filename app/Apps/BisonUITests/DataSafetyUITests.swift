import BisonAXID
import XCTest

/// Bison never changes data the user didn't ask it to: a delete asks first and removes exactly the chosen documents,
/// Cancel changes nothing, views and read-only connections refuse writes, production asks for the typed name, and a
/// pipeline that writes asks before it runs. Runs on the in-memory demo catalog, so it needs no server.
// spec: EDT-05, EDT-06, CONN-08, CONN-17, AGG-03, QRY-10
@MainActor
final class DataSafetyUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private var confirmation: XCUIElement { any(AXID.Confirm.sheet) }
    private var confirmButton: XCUIElement { app.buttons[AXID.Confirm.confirm] }
    private var cancelButton: XCUIElement { app.buttons[AXID.Confirm.cancel] }
    private var grid: XCUIElement { app.tables.firstMatch }

    /// Launches the demo catalog, lets `configure` change the "Sample" connection in its editor, and opens a collection
    /// of `qa_shop` (240 orders, 48 of them paid).
    private func open(
        _ collection: String = "orders", status: String = "1–50 of ~240",
        configure: ((MainWindowPage) -> Void)? = nil
    ) -> MainWindowPage {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        let sample = page.connection("Sample")
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        if let configure {
            sample.rightClick()
            page.menuItem(AXID.Sidebar.menuEdit, title: "Edit…").click()
            XCTAssertTrue(page.sheet.waitForExistence(timeout: 5))
            configure(page)
            page.addButton.click()
            XCTAssertTrue(page.sheet.waitForNonExistence(timeout: 5))
        }
        page.expand(page.connection("Sample"))
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
        page.expand(page.database("qa_shop"))
        let row = page.collection("qa_shop", collection)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        XCTAssertTrue(page.waitForStatus(prefix: status), page.documentsStatus.label)
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        return page
    }

    private func markProduction(_ page: MainWindowPage) {
        page.environmentPicker.click()
        app.menuItems["Production"].click()
    }

    private func markReadOnly(_ page: MainWindowPage) {
        let toggle = any(AXID.NewConnection.readOnly)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertEqual(toggle.value as? Int, 1, "the connection is now read-only")
    }

    /// A point on row `index`, near its leading edge: a row is as wide as all its columns, often wider than the window,
    /// so its middle can be out of view.
    private func row(_ index: Int) -> XCUICoordinate {
        grid.tableRows.element(boundBy: index).coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
    }

    /// Opens the grid's context menu on a row (the first by default) and chooses `title`.
    private func chooseRowCommand(_ title: String, row index: Int = 0) {
        row(index).rightClick()
        let item = app.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is in the row's menu")
        item.click()
    }

    /// Selects rows `0…last` with a click and a Shift-click, like a user would.
    private func selectRows(through last: Int) {
        row(0).click()
        XCUIElement.perform(withKeyModifiers: .shift) { row(last).click() }
    }

    /// Runs the query again (the query bar's Run) and checks the status line. The line may read the same before the
    /// new page arrives, so a check that something changed belongs in a status that differs (as "~239" after a delete).
    private func rerun(_ page: MainWindowPage, expecting prefix: String) {
        let run = app.buttons[AXID.Query.run]
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        run.click()
        XCTAssertTrue(page.waitForStatus(prefix: prefix), page.documentsStatus.label)
    }

    // MARK: Documents

    // spec: EDT-05
    func testDeletingADocumentAsksFirstCancelKeepsItAndConfirmRemovesOnlyThatOne() {
        let page = open()
        chooseRowCommand("Delete Document…")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), "a delete always asks")
        XCTAssertTrue(page.text(of: confirmation).contains("Delete 1 document"), page.text(of: confirmation))
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        rerun(page, expecting: "1–50 of ~240")

        chooseRowCommand("Delete Document…")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~239"), page.documentsStatus.label)
    }

    // spec: EDT-05
    func testDeletingSelectedRowsRemovesExactlyThoseRows() {
        let page = open()
        selectRows(through: 2)
        chooseRowCommand("Delete 3 Documents…", row: 1)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(page.text(of: confirmation).contains("3 documents"), page.text(of: confirmation))
        confirmButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~237"), page.documentsStatus.label)
    }

    // spec: EDT-05
    func testAViewOffersNoWayToChangeItsDocuments() {
        _ = open("paid_orders", status: "1–48")
        XCTAssertFalse(app.buttons[AXID.Documents.insert].isEnabled, "views can't take inserts")
        row(0).rightClick()
        XCTAssertTrue(app.menuItems["Open Document…"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuItems["Delete Document…"].exists)
        XCTAssertFalse(app.menuItems["Duplicate Document…"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    // spec: CONN-17
    func testAReadOnlyConnectionRefusesADeleteWithoutAsking() {
        let page = open(configure: markReadOnly)
        chooseRowCommand("Delete Document…")
        // The banner is one region; its message is one of its texts.
        let refusal = app.descendants(matching: .any).matching(identifier: AXID.Documents.writeProblem).firstMatch
        XCTAssertTrue(refusal.waitForExistence(timeout: 5), "the refusal is shown in the window")
        let message = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "read-only", "read-only")
        ).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertFalse(confirmation.exists, "nothing to confirm: the write never runs")
        rerun(page, expecting: "1–50 of ~240")
    }

    // spec: CONN-08, EDT-06
    func testProductionBulkDeleteNeedsTheCollectionsNameTypedExactly() {
        let page = open(configure: markProduction)
        XCTAssertTrue(page.environmentBar.waitForExistence(timeout: 5))
        selectRows(through: 1)
        chooseRowCommand("Delete 2 Documents…")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let typed = app.textFields[AXID.Confirm.typed]
        XCTAssertTrue(typed.waitForExistence(timeout: 5), "production asks for the typed name")
        XCTAssertFalse(confirmButton.isEnabled)
        typed.click()
        typed.typeText("Orders")
        XCTAssertFalse(confirmButton.isEnabled, "the name must match exactly, case included")
        typed.typeKey("a", modifierFlags: .command)
        typed.typeText("orders\r")
        XCTAssertTrue(confirmation.exists, "Return doesn't confirm a destructive write")
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))

        // Cancel deleted nothing: confirming now leaves 238 of the 240.
        selectRows(through: 1)
        chooseRowCommand("Delete 2 Documents…")
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        typed.click()
        typed.typeText("orders")
        XCTAssertTrue(confirmButton.isEnabled)
        confirmButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~238"), page.documentsStatus.label)
    }

    // spec: EDT-05, EDT-01
    func testRowsWhoseIDTheProjectionComputesCantBeDeleted() {
        let page = open()
        app.buttons[AXID.Query.options].click()
        let projection = app.textViews[AXID.Query.field("projection")]
        XCTAssertTrue(projection.waitForExistence(timeout: 5))
        projection.click()
        // Each row shows the customer's email as its `_id`: deleting by it could reach a document with that `_id`.
        projection.typeText("{ _id: '$userEmail', status: 1 }\r")
        XCTAssertTrue(page.waitForStatus(prefix: "1–50"), page.documentsStatus.label)
        chooseRowCommand("Delete Document…")
        let message = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "changes _id", "changes _id")
        ).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5), "the refusal says why")
        XCTAssertFalse(confirmation.exists, "nothing to confirm: nothing is deleted")
    }

    // MARK: Indexes

    // spec: IDX-02
    func testATTLIndexTakesWholeSecondsAndAsksBeforeItsCreated() {
        let page = open()
        let section = page.collectionSection("qa_shop", "orders", "indexes")
        XCTAssertTrue(section.waitForExistence(timeout: 5))
        section.click()
        let create = app.buttons[AXID.Indexes.create]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.click()
        let key = app.textFields[AXID.Indexes.keyField].firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        key.click()
        key.typeText("createdAt")
        let ttl = app.textFields[AXID.Indexes.expireAfter]
        ttl.click()
        ttl.typeText("30d")
        app.buttons[AXID.Indexes.confirmCreate].click()
        let issue = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "whole seconds", "whole seconds")
        ).firstMatch
        XCTAssertTrue(issue.waitForExistence(timeout: 5), "\"30d\" is refused, never read as 30 seconds")
        XCTAssertFalse(confirmation.exists)

        page.replaceText(of: ttl, with: "86400")
        app.buttons[AXID.Indexes.confirmCreate].click()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), "a TTL index deletes documents: it asks")
        XCTAssertTrue(any(AXID.Confirm.warning).waitForExistence(timeout: 5), "with the TTL warning")
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(any(AXID.Indexes.createSheet).exists, "the form stays open with the draft")
    }

    // MARK: Aggregation

    /// Types a pipeline into the Text mode of the collection's Aggregation section.
    private func enterPipeline(_ page: MainWindowPage, _ text: String) {
        let section = page.collectionSection("qa_shop", "orders", "aggregation")
        XCTAssertTrue(section.waitForExistence(timeout: 5))
        section.click()
        XCTAssertTrue(any(AXID.Aggregation.view).waitForExistence(timeout: 5))
        let modes = app.radioGroups[AXID.Aggregation.mode]
        XCTAssertTrue(modes.waitForExistence(timeout: 5))
        modes.radioButtons["Text"].click()
        let raw = app.textViews[AXID.Aggregation.raw]
        XCTAssertTrue(raw.waitForExistence(timeout: 5))
        raw.click()
        raw.typeKey("a", modifierFlags: .command)
        raw.typeText(text)
    }

    // spec: AGG-03
    func testAPipelineThatWritesAsksBeforeItRunsAndCancelRunsNothing() {
        let page = open()
        enterPipeline(page, "[{ $match: { status: 'paid' } }, { $out: 'paid_copy' }]")
        let run = app.buttons[AXID.Aggregation.run]
        XCTAssertTrue(page.waitForLabel(of: run, containing: "Run & Write"), page.text(of: run))
        run.click()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), "a write stage always asks")
        XCTAssertTrue(page.text(of: confirmation).contains("qa_shop.paid_copy"), page.text(of: confirmation))
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertFalse(page.collection("qa_shop", "paid_copy").exists, "nothing was written")
    }

    // spec: AGG-03, CONN-08
    func testOnProductionAPipelineThatWritesNeedsItsTargetTyped() {
        let page = open(configure: markProduction)
        enterPipeline(page, "[{ $out: 'orders_backup' }]")
        app.buttons[AXID.Aggregation.run].click()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let typed = app.textFields[AXID.Confirm.typed]
        XCTAssertTrue(typed.waitForExistence(timeout: 5))
        XCTAssertFalse(confirmButton.isEnabled)
        typed.click()
        typed.typeText("orders")
        XCTAssertFalse(confirmButton.isEnabled, "the name typed is what's written to, not what's read")
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
    }

    // MARK: Query Builder scripts

    private func openQueryBuilder(on database: String = "qa_shop") -> XCUIElement {
        let row = any(AXID.Sidebar.queryBuilder)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertTrue(any(AXID.QueryBuilder.view).waitForExistence(timeout: 5))
        for (picker, title) in [(AXID.QueryBuilder.connection, "Sample"), (AXID.QueryBuilder.database, database)] {
            let popUp = app.popUpButtons[picker]
            XCTAssertTrue(popUp.waitForExistence(timeout: 5))
            // The database menu fills in once the connection is chosen: choosing before then picks nothing, and a
            // script would run on another database.
            XCTAssertTrue(wait(for: popUp, "isEnabled == true"))
            popUp.click()
            app.menuItems[title].click()
            XCTAssertTrue(wait(for: popUp, "value == '\(title)'"), "\(picker) shows \(title)")
        }
        let editor = app.textViews[AXID.QueryBuilder.editor]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        return editor
    }

    private func wait(for element: XCUIElement, _ predicate: String, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func runScript(_ editor: XCUIElement, _ text: String) {
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(text)
        editor.typeKey(.return, modifierFlags: .command)
    }

    // spec: QRY-10, CONN-17
    func testAScriptOnAReadOnlyConnectionIsRefusedWithoutAsking() {
        let page = open(configure: markReadOnly)
        let editor = openQueryBuilder()
        runScript(editor, "db.orders.deleteMany({ status: 'paid' })")
        let error = any(AXID.QueryBuilder.error)
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(page.text(of: error).contains("read-only"), page.text(of: error))
        XCTAssertFalse(confirmation.exists)

        runScript(editor, "db.orders.countDocuments({ status: 'paid' })")
        let status = app.staticTexts[AXID.QueryBuilder.status]
        XCTAssertTrue(page.waitForLabel(of: status, containing: "48"), page.text(of: status))
    }

    // spec: QRY-10
    func testDecliningAScriptsFirstWriteStopsTheScriptBeforeItsOtherWrites() {
        let page = open()
        let editor = openQueryBuilder()
        // The second write would run unasked if declining the first didn't end the run, even though it's caught.
        runScript(
            editor,
            "try { db.orders.deleteOne({ status: 'paid' }) } catch (e) {}\rdb.users.deleteMany({ name: { $exists: true } })"
        )
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        cancelButton.click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(any(AXID.QueryBuilder.error).waitForExistence(timeout: 5))
        XCTAssertFalse(confirmation.waitForExistence(timeout: 2), "the run ended: nothing else asks")

        runScript(editor, "db.users.countDocuments({})")
        let status = app.staticTexts[AXID.QueryBuilder.status]
        XCTAssertTrue(page.waitForLabel(of: status, containing: "120"), page.text(of: status))
    }
}
