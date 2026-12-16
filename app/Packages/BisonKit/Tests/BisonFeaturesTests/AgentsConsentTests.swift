import BisonDomain
import BisonTestSupport
import Foundation
import MCPAudit
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import Testing

@testable import BisonFeatures

/// A host with agents off, on its own defaults.
@MainActor
private func offHost() throws -> (AgentsHost, UserDefaults) {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    let workspace = WorkspaceModel(
        connections: [ConnectionProfile(name: "Local", uri: "mongodb://h")], connector: ScriptedDatabaseConnector())
    let host = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(), defaults: defaults, presenter: DenyAllPresenter())
    return (host, defaults)
}

@MainActor
@Test(
    "turning agents on asks first; allowing turns them on and then asks for notifications",
    .spec("MCP-01", "MCP-23"), .timeLimit(.minutes(3)))
func consentTurnsAgentsOn() async throws {
    let (host, defaults) = try offHost()
    var permissionRequests = 0
    host.requestNotificationPermission = { permissionRequests += 1 }

    host.setEnabled(true)
    // Nothing listens before the user agrees.
    #expect(host.isAskingToEnable && !host.preferences.isEnabled)
    #expect(permissionRequests == 0)
    await host.apply()
    #expect(host.serverURL == nil)

    await host.confirmEnable()
    #expect(!host.isAskingToEnable && host.preferences.isEnabled)
    #expect(AgentPreferences.load(from: defaults).isEnabled)
    #expect(permissionRequests == 1)
    await host.settled()
    #expect(host.serverURL != nil)

    // Already on: the switch asks nothing more, and a stray confirmation does nothing.
    host.setEnabled(true)
    #expect(!host.isAskingToEnable)
    await host.confirmEnable()
    #expect(permissionRequests == 1)

    // Off never asks, and the next time on asks again.
    host.setEnabled(false)
    #expect(!host.preferences.isEnabled && !host.isAskingToEnable)
    await host.apply()
    #expect(host.status == .off)
    host.setEnabled(true)
    #expect(host.isAskingToEnable)
    host.cancelEnable()
}

@MainActor
@Test("declining leaves agents off, and so does turning the switch off while Tallhorn asks", .spec("MCP-01"))
func consentDeclined() async throws {
    let (host, defaults) = try offHost()
    host.setEnabled(true)
    host.cancelEnable()
    #expect(!host.isAskingToEnable && !host.preferences.isEnabled)
    #expect(!AgentPreferences.load(from: defaults).isEnabled)

    host.setEnabled(true)
    host.setEnabled(false)
    #expect(!host.isAskingToEnable && !host.preferences.isEnabled)
    // Without a channel (tests, UI tests), allowing still works and asks nothing of the system.
    host.setEnabled(true)
    await host.confirmEnable()
    #expect(host.preferences.isEnabled)
    host.setEnabled(false)
    await host.apply()
}

@MainActor
@Test(
    "launch arguments can't turn agents on or loosen their approval and redaction", .spec("MCP-01", "MCP-03"),
    .timeLimit(.minutes(3)))
func launchArgumentsIgnored() async throws {
    // What `open -a Bison --args -agents.preferences <hex>` puts in the argument domain.
    var injected = AgentPreferences()
    injected.isEnabled = true
    injected.confirmation = .never
    injected.redactionPatterns = []
    injected.shareSelectedDocuments = true
    let original = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { UserDefaults.standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
    var arguments = original
    arguments[AgentPreferences.defaultsKey] = try JSONEncoder().encode(injected)
    UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)

    let (host, defaults) = try offHost()
    #expect(host.preferences == AgentPreferences())
    #expect(
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[AgentPreferences.defaultsKey] == nil)
    host.launch()
    await host.settled()
    #expect(host.status == .off)

    // The user's own Settings still count.
    var stored = AgentPreferences()
    stored.confirmation = .onlyProduction
    stored.save(to: defaults)
    #expect(AgentPreferences.load(from: defaults).confirmation == .onlyProduction)
}

@Test("settings found only in another defaults domain, such as the global one, don't count", .spec("MCP-01", "MCP-03"))
func otherDomainsIgnored() throws {
    let name = "bison.tests.\(UUID().uuidString)"
    let other = "bison.tests.other.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    let elsewhere = try #require(UserDefaults(suiteName: other))
    defer {
        defaults.removePersistentDomain(forName: name)
        elsewhere.removePersistentDomain(forName: other)
    }
    // What `defaults write -g agents.preferences …` would plant, seen through Bison's defaults.
    var planted = AgentPreferences()
    planted.isEnabled = true
    planted.confirmation = .never
    planted.redactionPatterns = []
    elsewhere.set(try JSONEncoder().encode(planted), forKey: AgentPreferences.defaultsKey)
    defaults.addSuite(named: other)
    #expect(defaults.data(forKey: AgentPreferences.defaultsKey) != nil)
    #expect(AgentPreferences.load(from: defaults, ignoringDomains: [other]) == AgentPreferences())

    // Saved by Bison's own Settings, a setting counts again.
    var mine = AgentPreferences()
    mine.confirmation = .onlyProduction
    mine.save(to: defaults)
    #expect(AgentPreferences.load(from: defaults, ignoringDomains: [other]).confirmation == .onlyProduction)
    #expect(AgentPreferences.load(from: defaults).confirmation == .onlyProduction)
}

/// `defaults -currentHost write -g …` lands in a per-host global domain that `UserDefaults` reads but
/// `persistentDomain(forName:)` doesn't list: settings found there don't count either, and Bison never saves them.
@Test("settings planted in the per-host global domain don't count", .spec("MCP-01"))
func perHostGlobalIgnored() throws {
    let name = "bison.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var planted = AgentPreferences()
    planted.isEnabled = true
    planted.confirmation = .never
    planted.redactionPatterns = []
    let data = try JSONEncoder().encode(planted)
    defaults.set(data, forKey: AgentPreferences.defaultsKey)  // as UserDefaults would show it
    #expect(AgentPreferences.load(from: defaults, ignoringDomains: [], hostGlobal: { data }) == AgentPreferences())
    #expect(AgentPreferences.load(from: defaults, ignoringDomains: [], hostGlobal: { nil }).isEnabled)
    // This Mac's own per-host global domain holds no agent settings.
    #expect(AgentPreferences.currentHostGlobalData() == nil)
}

@Test("a stored automatic port below 1024 is ignored", .spec("MCP-13"))
func privilegedAutomaticPortIgnored() throws {
    for (stored, kept): (Int, UInt16) in [(80, 0), (1023, 0), (1024, 1024), (51289, 51289)] {
        let preferences = try JSONDecoder().decode(
            AgentPreferences.self, from: Data(#"{"automaticPort": \#(stored)}"#.utf8))
        #expect(preferences.automaticPort == kept, "\(stored)")
    }
}
