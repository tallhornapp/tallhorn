import AppKit
import BisonAXID
import BisonDomain
import BisonTestSupport
import Foundation
import MCPAppKitUI
import MCPAudit
import SuiteCore
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SwiftUI
import Testing
import UniformTypeIdentifiers
import UserNotifications

@testable import BisonFeatures
@testable import BisonUI

// What App Review checks in the running app: the Help menu, the privacy
// policy, consent before agents get data, and the menus and panels a reviewer may try.

@MainActor
private func offHost() throws -> AgentsHost {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    let workspace = WorkspaceModel(
        connections: [ConnectionProfile(name: "Local", uri: "mongodb://h")], connector: ScriptedDatabaseConnector())
    return AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
}

/// Stands in for `UNUserNotificationCenter` and counts the permission prompts.
private final class CountingNotificationCenter: SystemNotificationCenterAPI {
    weak var delegate: (any UNUserNotificationCenterDelegate)?
    private(set) var authorizationRequests = 0
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequests += 1
        return true
    }
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {}
    func add(_ request: UNNotificationRequest) async throws {}
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
}

@MainActor
@Test(
    "the Help menu opens Tallhorn Help, the privacy policy and the terms of use on the website, then Acknowledgements")
func helpMenu() async throws {
    var opened: [URL] = []
    var acknowledgements = 0
    let commands = HelpCommands(open: { opened.append($0) }, showAcknowledgements: { acknowledgements += 1 })
    let menu = await contextMenu(with: commands)
    // No stock "Bison Help" that only says help isn't available.
    #expect(titles(of: menu) == ["Tallhorn Help", "Privacy Policy", "Terms of Use", "Acknowledgements"])
    choose("Tallhorn Help", in: menu)
    choose("Privacy Policy", in: menu)
    choose("Terms of Use", in: menu)
    choose("Acknowledgements", in: menu)
    let support = try #require(BisonLinks.support)
    let privacy = try #require(BisonLinks.privacyPolicy)
    let terms = try #require(BisonLinks.termsOfUse)
    #expect(opened == [support, privacy, terms])
    #expect(acknowledgements == 1)
}

@MainActor
@Test(
    "the consent sheet says where agents' data goes, and its buttons allow or cancel", .spec("MCP-01"),
    .timeLimit(.minutes(3)))
func consentSheet() async throws {
    var allowed = 0
    var cancelled = 0
    let host = await hostView(
        AgentsConsentSheet(allow: { allowed += 1 }, cancel: { cancelled += 1 }), size: CGSize(width: 480, height: 400))
    #expect(shows("Allow AI agents to use Tallhorn?", in: host))
    // It names who receives the data (App Review guideline 5.1.2(i)).
    #expect(
        shows(
            "What an agent reads goes to that AI app, which may send it to its AI provider, for example Anthropic or OpenAI. That includes connection, database and field names, documents and query results, what you have open or selected in Tallhorn, and your saved queries and dashboards. Tallhorn itself sends nothing to its developer.",
            in: host))
    // And it doesn't claim more approval than there is.
    #expect(
        shows(
            "New connections are Blocked until you choose what agents may do in Connection ▸ Edit ▸ Agents. Fields matching your redaction patterns stay hidden. Writes to your databases ask for your approval as set in this pane; agents can also save queries and change dashboards without asking.",
            in: host))
    // The full policy and terms are a click away before anything is allowed.
    #expect(hostedElement(AXID.Legal.privacyPolicy, in: host) != nil)
    #expect(hostedElement(AXID.Legal.termsOfUse, in: host) != nil)
    press(AXID.Agents.consentCancel, in: host)
    #expect(cancelled == 1 && allowed == 0)
    press(AXID.Agents.consentAllow, in: host)
    #expect(allowed == 1)
}

@MainActor
@Test("the Settings switch asks before turning agents on, and closing the sheet declines", .spec("MCP-01"))
func consentBindings() throws {
    let agents = try offHost()
    let enabled = AgentsSettingsPane.enabledBinding(agents)
    let asking = AgentsSettingsPane.consentBinding(agents)
    #expect(!enabled.wrappedValue && !asking.wrappedValue)
    enabled.wrappedValue = true
    #expect(asking.wrappedValue && !enabled.wrappedValue)
    asking.wrappedValue = false  // Escape, or the sheet closing some other way
    #expect(!agents.isAskingToEnable && !agents.preferences.isEnabled)
}

@MainActor
@Test(
    "allowing agents asks for notification permission once, through the app's channel", .spec("MCP-01", "MCP-23"),
    .timeLimit(.minutes(3)))
func consentAsksForNotifications() async throws {
    let agents = try offHost()
    let center = CountingNotificationCenter()
    let channel = AppEnvironment.makeNotificationChannel(center)
    AppEnvironment.askForNotifications(through: channel, when: agents)
    #expect(center.authorizationRequests == 0)  // never at launch
    agents.setEnabled(true)
    await agents.confirmEnable()
    #expect(center.authorizationRequests == 1)
    agents.setEnabled(false)
    await agents.apply()

    // Tests and UI tests have no channel: nothing is wired, and nothing asks.
    let quiet = try offHost()
    AppEnvironment.askForNotifications(through: nil, when: quiet)
    #expect(quiet.requestNotificationPermission == nil)
}

@MainActor
@Test("client config files open in the real home folder, and a missing one can be created", .spec("MCP-14"))
func clientConfigLocations() throws {
    // In the sandbox `~` means the container; clients keep their config in the user's own home.
    #expect(ClientSetupSheet.expandingHome(in: "~/.cursor/mcp.json", home: "/Users/me") == "/Users/me/.cursor/mcp.json")
    #expect(ClientSetupSheet.expandingHome(in: "~", home: "/Users/me") == "/Users/me")
    #expect(ClientSetupSheet.expandingHome(in: "/etc/mcp.json", home: "/Users/me") == "/etc/mcp.json")
    #expect(ClientSetupSheet.expandingHome(in: "~other/mcp.json", home: "/Users/me") == "~other/mcp.json")
    #expect(ClientSetupSheet.expandingHome(in: "~/.cursor/mcp.json", home: nil) == "~/.cursor/mcp.json")

    let home = try #require(UserHomeDirectory.path)
    let panel = ClientSetupSheet.newConfigurationPanel(
        suggested: "~/Library/Application Support/Claude/claude_desktop_config.json")
    #expect(panel.directoryURL?.path == home + "/Library/Application Support/Claude")
    #expect(panel.nameFieldStringValue == "claude_desktop_config.json")
    #expect(panel.showsHiddenFiles && panel.canCreateDirectories)
    // The client looks for that exact name: the extension stays and shows.
    #expect(panel.allowedContentTypes == [.json] && !panel.isExtensionHidden)
    #expect(panel.prompt == "Create" && panel.message == "Create the client's configuration file.")
    // Without a documented path the panel keeps its own defaults.
    let plain = NSSavePanel()
    let unplaced = ClientSetupSheet.newConfigurationPanel(suggested: nil)
    #expect(unplaced.directoryURL == plain.directoryURL && unplaced.nameFieldStringValue == plain.nameFieldStringValue)
}

@MainActor
@Test(
    "a config file created from the sheet holds Tallhorn's entry, and one that exists keeps its other servers",
    .spec("MCP-14"), .timeLimit(.minutes(3)))
func createdConfigFile() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = ClientSetupModel(serverURL: URL(string: "http://127.0.0.1:4100/mcp"), token: "secret-token")
    model.client = .cursor
    let created = directory.appending(path: "mcp.json")
    model.addToFile(at: created)
    let text = try String(contentsOf: created, encoding: .utf8)
    #expect(text.contains("\"tallhorn\"") && text.contains("http://127.0.0.1:4100/mcp"))

    // The file holds the token and any user on the Mac can reach the loopback server: only its owner may read it.
    #expect(try permissions(of: created) == 0o600)

    let existing = directory.appending(path: "existing.json")
    try Data(#"{"mcpServers":{"other":{"url":"http://example.test"}}}"#.utf8).write(to: existing)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: existing.path)
    model.addToFile(at: existing)
    let merged = try String(contentsOf: existing, encoding: .utf8)
    #expect(merged.contains("\"other\"") && merged.contains("\"tallhorn\""))
    #expect(try permissions(of: existing) == 0o600)

    // A dotfiles symlink stays a link, and the file it points to is the one restricted.
    let target = directory.appending(path: "dotfiles-mcp.json")
    try Data("{}".utf8).write(to: target)
    try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: target.path)
    let link = directory.appending(path: "linked.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    model.addToFile(at: link)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
    #expect(try String(contentsOf: target, encoding: .utf8).contains("\"tallhorn\""))
    #expect(try permissions(of: target) == 0o600)

    // A dotfiles link whose file doesn't exist yet: the file is created where it points, owner-only from the start.
    let missing = directory.appending(path: "dotfiles-new.json")
    let dangling = directory.appending(path: "dangling.json")
    try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
    model.addToFile(at: dangling)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path) == missing.path)
    #expect(try String(contentsOf: missing, encoding: .utf8).contains("\"tallhorn\""))
    #expect(try permissions(of: missing) == 0o600)
}

private func permissions(of url: URL) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
}

@MainActor
@Test(
    "Settings ▸ Agents shows the consent sheet when the switch turns on, and Allow turns agents on",
    .spec("MCP-01"), .timeLimit(.minutes(3)))
func consentSheetInPane() async throws {
    let agents = try offHost()
    let before = openWindows()
    let host = await hostView(AgentsSettingsPane(agents: agents), size: CGSize(width: 620, height: 760))
    AgentsSettingsPane.enabledBinding(agents).wrappedValue = true
    await settle(host)
    // A window that's never on screen gets its sheet as a window of its own; no other test shows this one.
    try await waitWhile { presented(containing: AXID.Agents.consentAllow, since: before) == nil }
    let sheet = try #require(presented(containing: AXID.Agents.consentAllow, since: before))
    #expect(!agents.preferences.isEnabled)
    press(AXID.Agents.consentAllow, in: sheet)
    try await waitUntil { agents.preferences.isEnabled && !agents.isAskingToEnable }
    await agents.apply()
    #expect(agents.serverURL != nil)
    agents.setEnabled(false)
    await agents.apply()
}

@MainActor
@Test("quitting while Tallhorn asks about agents closes the sheet and leaves them off", .spec("MCP-01"))
func quitCancelsConsent() throws {
    let saved = (AppQuit.hasUnsavedWork, AppQuit.isConfirmed, AppQuit.discardEditors)
    defer { (AppQuit.hasUnsavedWork, AppQuit.isConfirmed, AppQuit.discardEditors) = saved }
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-quit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let environment = AppEnvironment.withAgentUI(
        configuration: LaunchConfiguration(mode: .uiTest, dataDirectory: directory),
        notificationCenter: CountingNotificationCenter())
    _ = BisonScenes(environment: environment)
    environment.agents.setEnabled(true)
    #expect(environment.agents.isAskingToEnable)
    AppQuit.discardEditors()
    #expect(!environment.agents.isAskingToEnable && !environment.agents.preferences.isEnabled)
}

@MainActor
@Test("About Tallhorn lists the privacy policy and the terms of use as links")
func aboutPanelLinks() throws {
    let credits = AboutPanel.credits()
    #expect(credits.string == "Privacy Policy  ·  Terms of Use")
    var links: [String: URL] = [:]
    credits.enumerateAttribute(.link, in: NSRange(location: 0, length: credits.length)) { value, range, _ in
        if let url = value as? URL { links[(credits.string as NSString).substring(with: range)] = url }
    }
    let privacy = try #require(BisonLinks.privacyPolicy)
    let terms = try #require(BisonLinks.termsOfUse)
    #expect(links == ["Privacy Policy": privacy, "Terms of Use": terms])
}
