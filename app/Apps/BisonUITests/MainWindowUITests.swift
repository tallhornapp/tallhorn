import BisonAXID
import XCTest

/// Main window, sidebar, New Connection.
// spec: UI-01, UI-02, UI-05, CONN-01
@MainActor
final class MainWindowUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    func testFreshLaunchShowsEmptyStateWithNewConnection() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.emptyState.waitForExistence(timeout: 10))
        XCTAssertTrue(page.newConnectionButton.exists)
    }

    func testAddingAConnectionShowsItInTheSidebarAndSelectsIt() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.newConnectionButton.waitForExistence(timeout: 10))
        page.newConnectionButton.click()
        XCTAssertTrue(page.sheet.waitForExistence(timeout: 5))
        page.uriField.click()
        page.uriField.typeKey("a", modifierFlags: .command)
        page.uriField.typeText("mongodb://db.example.com:27017")
        page.addButton.click()
        XCTAssertTrue(page.sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(page.connection("db.example.com:27017").waitForExistence(timeout: 5))
        XCTAssertTrue(page.connectionDetail.waitForExistence(timeout: 5))
    }

    func testInvalidConnectionStringDisablesAdd() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.newConnectionButton.waitForExistence(timeout: 10))
        page.newConnectionButton.click()
        page.uriField.click()
        page.uriField.typeKey("a", modifierFlags: .command)
        page.uriField.typeText("http://nope")
        XCTAssertFalse(page.addButton.isEnabled)
        page.cancelButton.click()
        XCTAssertTrue(page.sheet.waitForNonExistence(timeout: 5))
    }

    func testOpeningAConnectionRevealsDatabasesAndCollections() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        let sample = page.connection("Sample")
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        XCTAssertTrue(page.noSelection.exists)

        page.expand(sample)
        let shop = page.database("qa_shop")
        XCTAssertTrue(shop.waitForExistence(timeout: 5))

        page.expand(shop)
        let orders = page.collection("qa_shop", "orders")
        XCTAssertTrue(orders.waitForExistence(timeout: 5))
        XCTAssertTrue(page.collection("qa_shop", "paid_orders").exists)

        orders.click()
        XCTAssertTrue(page.documentsStatus.waitForExistence(timeout: 5))  // the collection opens its documents
    }

    /// The real app, real driver and a real replica set (no demo catalog). `local.startup_log` exists on every
    /// replica set, so nothing needs seeding.
    func testBrowsingARealDeploymentThroughTheLiveDriver() throws {
        let uri = ProcessInfo.processInfo.environment["BISON_TEST_MONGODB_URI"] ?? ""
        try XCTSkipIf(uri.isEmpty, "No test replica set; run app/scripts/test.sh all")
        app = BisonAppDriver.launch(extraEnvironment: ["BISON_TEST_MONGODB_URI": uri])
        let page = MainWindowPage(app: app)
        let cluster = page.connection("Test Cluster")
        XCTAssertTrue(cluster.waitForExistence(timeout: 10))

        page.expand(cluster)
        let local = page.database("local")
        XCTAssertTrue(local.waitForExistence(timeout: 15))

        page.expand(local)
        let startupLog = page.collection("local", "startup_log")
        XCTAssertTrue(startupLog.waitForExistence(timeout: 10))

        startupLog.click()
        XCTAssertTrue(page.documentsStatus.waitForExistence(timeout: 10))
        XCTAssertTrue(page.waitForStatus(prefix: "1–"))  // at least one real document loaded
    }

    func testContextMenuDisconnectsRefreshesAndReconnects() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        let sample = page.connection("Sample")
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        page.expand(sample)
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))

        sample.rightClick()
        page.menuItem(AXID.Sidebar.menuRefresh, title: "Refresh").click()
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))

        sample.rightClick()
        page.menuItem(AXID.Sidebar.menuDisconnect, title: "Disconnect").click()
        XCTAssertTrue(page.database("qa_shop").waitForNonExistence(timeout: 5))

        sample.rightClick()
        page.menuItem(AXID.Sidebar.menuConnect, title: "Connect").click()
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
    }

    func testUnreachableConnectionShowsErrorAndCanRetry() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        let unreachable = page.connection("Unreachable")
        XCTAssertTrue(unreachable.waitForExistence(timeout: 10))
        page.expand(unreachable)
        XCTAssertTrue(page.sidebarError.waitForExistence(timeout: 5))
        page.retryButton.click()
        XCTAssertTrue(page.sidebarError.waitForExistence(timeout: 5))
        XCTAssertTrue(page.detailConnectButton.waitForExistence(timeout: 5))  // "Try Again" in the detail pane
        page.detailConnectButton.click()
        XCTAssertTrue(page.sidebarError.waitForExistence(timeout: 5))
    }

    // spec: CONN-06
    func testConnectionsSurviveRelaunchAndCanBeDeleted() {
        let dataDirectory = BisonAppDriver.freshDataDirectory()
        app = BisonAppDriver.launch(dataDirectory: dataDirectory)
        var page = MainWindowPage(app: app)
        XCTAssertTrue(page.emptyState.waitForExistence(timeout: 10))
        page.addConnection(uri: "mongodb://user:secret@kept.example.com")
        XCTAssertTrue(page.connection("kept.example.com").waitForExistence(timeout: 5))
        BisonAppDriver.quit(app)

        app = BisonAppDriver.launch(dataDirectory: dataDirectory)
        page = MainWindowPage(app: app)
        let kept = page.connection("kept.example.com")
        XCTAssertTrue(kept.waitForExistence(timeout: 10), "connection should survive a relaunch")

        kept.rightClick()
        page.menuItem(AXID.Sidebar.menuDelete, title: "Delete…").click()
        XCTAssertTrue(page.confirmDeleteButton.waitForExistence(timeout: 5))
        page.confirmDeleteButton.click()
        XCTAssertTrue(kept.waitForNonExistence(timeout: 5))
        XCTAssertTrue(page.emptyState.waitForExistence(timeout: 5))
    }

    // spec: DOC-01, DOC-04
    func testSelectingACollectionShowsDocumentsAndPages() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.connection("Sample").waitForExistence(timeout: 10))
        page.expand(page.connection("Sample"))
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
        page.expand(page.database("qa_shop"))
        let orders = page.collection("qa_shop", "orders")
        XCTAssertTrue(orders.waitForExistence(timeout: 5))
        orders.click()

        XCTAssertTrue(page.documentsStatus.waitForExistence(timeout: 5))
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~240"), "\(page.documentsStatus.label)")
        XCTAssertTrue(app.tables.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.tables.firstMatch.tableRows.count, 50)
        XCTAssertFalse(page.previousPageButton.isEnabled)

        page.nextPageButton.click()
        XCTAssertTrue(page.waitForStatus(prefix: "51–100"), "\(page.documentsStatus.label)")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(page.waitForStatus(prefix: "1–50"), "\(page.documentsStatus.label)")
    }

    // spec: CONN-06
    func testUnopenableStoreShowsADismissibleBannerNotAnAlert() {
        app = BisonAppDriver.launch(dataDirectory: URL(fileURLWithPath: "/dev/null/bison"))
        let banner = app.descendants(matching: .any)[AXID.Main.problemBanner]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertEqual(app.dialogs.count + app.sheets.count, 0, "no modal alert at launch")
        app.buttons[AXID.Main.dismissProblem].click()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5))
    }

    func testCommandNOpensNewConnectionAndEscapeCancels() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.emptyState.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(page.sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(page.sheet.waitForNonExistence(timeout: 5))
    }

    func testCommandCommaOpensSettings() {
        app = BisonAppDriver.launch()
        XCTAssertTrue(MainWindowPage(app: app).emptyState.waitForExistence(timeout: 10))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["settings.general.dataFontSize"].waitForExistence(timeout: 5))
    }

    func testMainWindowPassesAccessibilityAudit() throws {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.connection("Sample").waitForExistence(timeout: 10))
        page.expand(page.connection("Sample"))
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
        // Audit the settled overview: its rows redraw as each database's statistics arrive, and an audit taken
        // meanwhile measured a row's contrast mid-redraw.
        let summary = app.descendants(matching: .any)[AXID.Overview.summary]
        XCTAssertTrue(page.waitForLabel(of: summary, containing: "documents"), page.text(of: summary))
        let overview = app.descendants(matching: .any)[AXID.Detail.connection]
        let settled = NSPredicate { _, _ in
            overview.activityIndicators.count == 0 && overview.progressIndicators.count == 0
        }
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 10), .completed
        )
        // Standard window buttons (traffic lights) are system chrome, outside Bison's control.
        let window = app.windows.firstMatch
        let chromeFrames = ["_XCUI:CloseWindow", "_XCUI:MinimizeWindow", "_XCUI:FullScreenWindow", "_XCUI:ZoomWindow"]
            .map { window.buttons[$0] }.filter(\.exists).map(\.frame)
        // Every issue is collected and reported at once: failing at the first one (continueAfterFailure is off) showed
        // one issue per CI run.
        var unexpected: [String] = []
        try app.performAccessibilityAudit { issue in
            // Only audit Bison's own content: skip system chrome and anything outside the window (e.g. Touch Bar).
            if let frame = issue.element?.frame,
                chromeFrames.contains(where: { $0.contains(frame) }) || !window.frame.contains(frame)
            {
                return true
            }
            // Known framework issue (macOS 26 SDK): NavigationSplitView's structural containers (window root,
            // sidebar column) are exposed as disabled, unlabeled groups without identifiers. Every group Bison
            // creates has an identifier and a label (`accessibilityContainer`), so skip only those.
            if issue.auditType == .sufficientElementDescription, let element = issue.element,
                element.elementType == .group, !element.isEnabled, element.identifier.isEmpty
            {
                return true
            }
            // SwiftUI's toolbar Menu (New ▸ …) is a menu button the audit finds no action on; it opens its menu.
            if issue.auditType == .action, issue.element?.elementType == .menuButton {
                return true
            }
            // The overview's Name cells: a SwiftUI Table cell is one element, so the audit measures the grey decorative
            // icon beside a database's name as the name's contrast. The name itself is primary text.
            let texts = [issue.element?.label ?? "", issue.element?.value as? String ?? ""]
            let databaseNames = ["qa_empty", "qa_many_tabs", "qa_shop", "qa_types"]
            if issue.auditType == .contrast,
                databaseNames.contains(where: { texts.contains($0) || issue.detailedDescription.hasSuffix(" \($0)") })
            {
                return true
            }
            // A lone narrow glyph (a "1" in a count column) in the primary text colour: at CI's 1x the audit measures
            // its few pixels as just under the ratio; longer text in the same column passes.
            if issue.auditType == .contrast, issue.compactDescription.hasPrefix("Contrast nearly passed"),
                texts.contains(where: { $0.count == 1 })
            {
                return true
            }
            let element = issue.element.map { "\($0.elementType) '\($0.identifier)' \($0.frame)" } ?? "no element"
            unexpected.append("\(issue.detailedDescription) — \(element)")
            return true
        }
        XCTAssertTrue(unexpected.isEmpty, "Accessibility audit:\n" + unexpected.joined(separator: "\n"))
    }
}
