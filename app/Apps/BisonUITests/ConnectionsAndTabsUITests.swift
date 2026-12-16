import BisonAXID
import XCTest

/// Connection editor, Test Connection, folders, production bar and in-app tabs.
// spec: CONN-01, CONN-05, CONN-08, UI-03
@MainActor
final class ConnectionsAndTabsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let app { BisonAppDriver.quit(app) }
    }

    // spec: CONN-01, CONN-08
    func testEditingAConnectionRenamesItMovesItIntoAFolderAndMarksProduction() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        let sample = page.connection("Sample")
        XCTAssertTrue(sample.waitForExistence(timeout: 10))
        sample.rightClick()
        page.menuItem(AXID.Sidebar.menuEdit, title: "Edit…").click()
        XCTAssertTrue(page.sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(page.addButton.label == "Save")

        page.replaceText(of: page.nameField, with: "Renamed")
        page.replaceText(of: page.folderField, with: "Work")
        page.environmentPicker.click()
        app.menuItems["Production"].click()
        page.addButton.click()
        XCTAssertTrue(page.sheet.waitForNonExistence(timeout: 5))

        XCTAssertTrue(page.connection("Renamed").waitForExistence(timeout: 5))
        XCTAssertTrue(page.folder("Work").exists)
        XCTAssertTrue(page.environmentBar.waitForExistence(timeout: 5), "production shows the red bar")
    }

    // spec: CONN-05
    func testTestConnectionAgainstARealDeploymentPassesEachStep() throws {
        let uri = ProcessInfo.processInfo.environment["BISON_TEST_MONGODB_URI"] ?? ""
        try XCTSkipIf(uri.isEmpty, "No test replica set; run app/scripts/test.sh all")
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.newConnectionButton.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(page.uriField.waitForExistence(timeout: 5))
        page.replaceText(of: page.uriField, with: uri)
        page.testButton.click()

        XCTAssertTrue(page.waitForLabel(of: page.testStep("server"), containing: "MongoDB", timeout: 20))
        XCTAssertTrue(
            page.text(of: page.testStep("connect")).contains("Replica set"), page.text(of: page.testStep("connect")))
        XCTAssertTrue(page.text(of: page.testStep("resolve")).contains("Not an SRV"))
    }

    // spec: CONN-05
    func testTestConnectionExplainsAnUnreachableHost() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.newConnectionButton.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(page.uriField.waitForExistence(timeout: 5))
        page.replaceText(of: page.uriField, with: "mongodb://127.0.0.1:1/?serverSelectionTimeoutMS=500")
        page.testButton.click()
        XCTAssertTrue(page.waitForLabel(of: page.testStep("connect"), containing: "Can't reach", timeout: 15))
        XCTAssertTrue(page.text(of: page.testStep("authenticate")).contains("Not reached"))
    }

    // spec: UI-03
    func testCollectionsOpenFromTheSidebarWithSectionsAndRecents() {
        app = BisonAppDriver.launch(sampleCatalog: true)
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.connection("Sample").waitForExistence(timeout: 10))
        page.expand(page.connection("Sample"))
        XCTAssertTrue(page.database("qa_shop").waitForExistence(timeout: 5))
        page.expand(page.database("qa_shop"))
        XCTAssertTrue(page.collection("qa_shop", "users").waitForExistence(timeout: 5))
        page.collection("qa_shop", "users").click()
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~120"), page.documentsStatus.label)
        page.collection("qa_shop", "orders").click()
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~240"), page.documentsStatus.label)

        // The collection expanded into its sections; Aggregation shows the pipeline builder.
        let aggregation = page.collectionSection("qa_shop", "orders", "aggregation")
        XCTAssertTrue(aggregation.waitForExistence(timeout: 5))
        aggregation.click()
        XCTAssertTrue(app.descendants(matching: .any)[AXID.Aggregation.view].waitForExistence(timeout: 5))

        // Recents lists both, most recent first; choosing users restores its documents.
        XCTAssertTrue(page.recent("qa_shop", "orders").exists)
        page.recent("qa_shop", "users").click()
        XCTAssertTrue(page.waitForStatus(prefix: "1–50 of ~120"), page.documentsStatus.label)
    }

    // spec: UI-03
    func testVisitedCollectionsAreRestoredAfterRelaunch() throws {
        let uri = ProcessInfo.processInfo.environment["BISON_TEST_MONGODB_URI"] ?? ""
        try XCTSkipIf(uri.isEmpty, "No test replica set; run app/scripts/test.sh all")
        let dataDirectory = BisonAppDriver.freshDataDirectory()
        let environment = ["BISON_TEST_MONGODB_URI": uri]
        app = BisonAppDriver.launch(dataDirectory: dataDirectory, extraEnvironment: environment)
        var page = MainWindowPage(app: app)
        XCTAssertTrue(page.connection("Test Cluster").waitForExistence(timeout: 10))
        page.expand(page.connection("Test Cluster"))
        XCTAssertTrue(page.database("local").waitForExistence(timeout: 15))
        page.expand(page.database("local"))
        XCTAssertTrue(page.collection("local", "startup_log").waitForExistence(timeout: 10))
        page.collection("local", "startup_log").click()
        XCTAssertTrue(page.recent("local", "startup_log").waitForExistence(timeout: 5))
        BisonAppDriver.quit(app)

        app = BisonAppDriver.launch(dataDirectory: dataDirectory, extraEnvironment: environment)
        page = MainWindowPage(app: app)
        XCTAssertTrue(
            page.recent("local", "startup_log").waitForExistence(timeout: 10), "Recents come back after relaunch")
    }
}

extension ConnectionsAndTabsUITests {
    // spec: CONN-01, CONN-02, CONN-04
    func testEveryEditorTabRewritesTheConnectionString() {
        app = BisonAppDriver.launch()
        let page = MainWindowPage(app: app)
        XCTAssertTrue(page.newConnectionButton.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(page.uriField.waitForExistence(timeout: 5))
        func uri() -> String { page.uriField.value as? String ?? "" }

        app.switches[AXID.NewConnection.srv].click()
        XCTAssertTrue(uri().hasPrefix("mongodb+srv://localhost"), uri())
        app.switches[AXID.NewConnection.srv].click()

        page.section("Authentication").click()
        page.replaceText(of: app.textFields[AXID.NewConnection.username], with: "ann")
        page.replaceText(of: app.textFields[AXID.NewConnection.authSource], with: "admin")
        app.secureTextFields[AXID.NewConnection.password].click()
        app.secureTextFields[AXID.NewConnection.password].typeText("pw")
        XCTAssertTrue(uri().hasPrefix("mongodb://ann@localhost:27017/?authSource=admin"), uri())
        XCTAssertFalse(uri().contains("pw"), "the password never appears in the URI")

        page.section("TLS").click()
        app.switches[AXID.NewConnection.tls].click()
        app.switches[AXID.NewConnection.allowInvalidCertificates].click()
        XCTAssertTrue(uri().contains("tls=true&tlsAllowInvalidCertificates=true"), uri())

        page.section("Advanced").click()
        app.switches[AXID.NewConnection.directConnection].click()
        page.replaceText(of: app.textFields[AXID.NewConnection.appName], with: "QA")
        page.replaceText(of: app.textFields[AXID.NewConnection.connectTimeout], with: "5000")
        page.replaceText(of: app.textFields[AXID.NewConnection.otherOptions], with: "w=1")
        XCTAssertTrue(uri().hasSuffix("directConnection=true&appName=QA&connectTimeoutMS=5000&w=1"), uri())

        page.addButton.click()
        XCTAssertTrue(page.connection("localhost:27017").waitForExistence(timeout: 5))
    }
}
