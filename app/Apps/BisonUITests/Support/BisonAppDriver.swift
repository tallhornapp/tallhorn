import BisonAXID
import XCTest

/// Launches Bison in UI-test mode with an isolated data directory (see CLAUDE.md → E2E launch contract).
@MainActor
enum BisonAppDriver {
    /// - Parameter dataDirectory: reuse a directory to simulate a relaunch; defaults to a fresh one.
    static func launch(
        sampleCatalog: Bool = false, dataDirectory: URL? = nil, extraEnvironment: [String: String] = [:]
    ) -> XCUIApplication {
        let app = XCUIApplication()
        let dataDir = dataDirectory ?? freshDataDirectory()
        var environment = ["BISON_UI_TEST": "1", "BISON_DATA_DIR": dataDir.path]
        if sampleCatalog { environment["BISON_SAMPLE_CATALOG"] = "1" }
        app.launchEnvironment = environment.merging(extraEnvironment) { $1 }
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        return app
    }

    /// Quits like a user (⌘Q) so the app exits normally and flushes its coverage profile completely.
    static func quit(_ app: XCUIApplication) {
        guard app.state != .notRunning else { return }
        app.typeKey("q", modifierFlags: .command)
        if !app.wait(for: .notRunning, timeout: 10) { app.terminate() }
    }

    static func freshDataDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "bison-uitest-\(UUID().uuidString)", isDirectory: true)
    }
}

/// Page object for the main window. Finds elements by the shared `AXID` constants only.
@MainActor
struct MainWindowPage {
    let app: XCUIApplication

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    var emptyState: XCUIElement { any(AXID.Main.emptyState) }
    var newConnectionButton: XCUIElement { app.buttons[AXID.Main.newConnectionButton] }
    var sheet: XCUIElement { any(AXID.NewConnection.sheet) }
    var uriField: XCUIElement { app.textFields[AXID.NewConnection.uri] }
    var addButton: XCUIElement { app.buttons[AXID.NewConnection.add] }
    var cancelButton: XCUIElement { app.buttons[AXID.NewConnection.cancel] }
    var noSelection: XCUIElement { any(AXID.Detail.noSelection) }
    var connectionDetail: XCUIElement { any(AXID.Detail.connection) }

    var sidebarError: XCUIElement { any(AXID.Sidebar.error) }
    var retryButton: XCUIElement { app.buttons[AXID.Sidebar.retry] }
    var detailConnectButton: XCUIElement { app.buttons[AXID.Detail.connectButton] }

    /// A context-menu item by identifier, falling back to its title (SwiftUI may not forward identifiers to NSMenuItem).
    func menuItem(_ identifier: String, title: String) -> XCUIElement {
        let byID = app.menuItems[identifier]
        return byID.exists ? byID : app.menuItems[title]
    }

    var confirmDeleteButton: XCUIElement { app.buttons[AXID.Dialog.confirmDelete] }

    /// Adds a connection through the New Connection sheet.
    func addConnection(uri: String) {
        app.typeKey("n", modifierFlags: .command)
        _ = uriField.waitForExistence(timeout: 5)
        uriField.click()
        uriField.typeKey("a", modifierFlags: .command)
        uriField.typeText(uri)
        addButton.click()
        _ = sheet.waitForNonExistence(timeout: 5)
    }

    var nameField: XCUIElement { app.textFields[AXID.NewConnection.name] }
    var folderField: XCUIElement { app.textFields[AXID.NewConnection.folder] }
    var environmentPicker: XCUIElement { app.popUpButtons[AXID.NewConnection.environment] }
    var testButton: XCUIElement { app.buttons[AXID.NewConnection.test] }
    /// A segment of the editor's section picker.
    func section(_ title: String) -> XCUIElement { app.radioButtons[title] }
    func testStep(_ kind: String) -> XCUIElement { any(AXID.NewConnection.testStep(kind)) }
    var environmentBar: XCUIElement { any(AXID.Main.environmentBar) }
    /// A collection's Documents / Aggregation / Indexes row in the sidebar (`section` is the raw value).
    func collectionSection(_ database: String, _ collection: String, _ section: String) -> XCUIElement {
        underAnyConnection(AXID.Sidebar.section(database, collection, section, connection: ""))
    }
    func recent(_ database: String, _ collection: String) -> XCUIElement {
        underAnyConnection(AXID.Sidebar.recent(database, collection, connection: ""))
    }
    func folder(_ name: String) -> XCUIElement { any(AXID.Sidebar.folder(name)) }

    /// Replaces a text field's contents like a user would (select all, type).
    func replaceText(of field: XCUIElement, with text: String) {
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    /// An element's visible text: its label, or its value (static texts expose text as the value).
    func text(of element: XCUIElement) -> String {
        [element.label, element.value as? String ?? ""].joined(separator: " ")
    }

    /// Waits until an element's label or value contains `text`.
    func waitForLabel(of element: XCUIElement, containing text: String, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout)
            == .completed
    }

    var documentsStatus: XCUIElement { app.staticTexts[AXID.Documents.status] }
    var nextPageButton: XCUIElement { app.buttons[AXID.Documents.next] }
    var previousPageButton: XCUIElement { app.buttons[AXID.Documents.previous] }

    /// Waits until the documents status line starts with `prefix` (e.g. "1–50").
    func waitForStatus(prefix: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: documentsStatus)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    func connection(_ name: String) -> XCUIElement { any(AXID.Sidebar.connection(name)) }
    func database(_ name: String) -> XCUIElement { underAnyConnection(AXID.Sidebar.database(name, connection: "")) }
    func collection(_ database: String, _ name: String) -> XCUIElement {
        underAnyConnection(AXID.Sidebar.collection(database, name, connection: ""))
    }

    /// A sidebar row whatever connection it's under: row identifiers name the connection
    /// (`sidebar.database.<connection>/<name>`), and a test usually has one connection open.
    private func underAnyConnection(_ identifierWithoutConnection: String) -> XCUIElement {
        let parts = identifierWithoutConnection.components(separatedBy: "/")
        let prefix = parts[0]
        let suffix = "/" + parts.dropFirst().joined(separator: "/")
        return app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", prefix, suffix)
        ).firstMatch
    }

    /// Selects a sidebar row and expands it with → (keyboard, like a user would).
    func expand(_ row: XCUIElement) {
        row.click()
        app.typeKey(.rightArrow, modifierFlags: [])
    }
}
