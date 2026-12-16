import Foundation
import SuiteKeychain
import SuiteTestSupport
import SuiteUpdates
import Testing

@testable import BisonFeatures

private let defaultDir = URL(fileURLWithPath: "/default/Tallhorn")

/// The Info dictionary is empty unless a test gives one: the test runner's own has a version, which a launch now reads
/// (AC13 of the spec of UPD-01…03).
private func resolve(
    _ env: [String: String], args: [String] = ["Tallhorn"], info: [String: Any] = [:], hooks: Bool = true
) -> LaunchConfiguration {
    LaunchConfiguration.resolve(
        environment: env, arguments: args, infoDictionary: info, defaultDataDirectory: defaultDir,
        honourTestHooks: hooks)
}

@Test("a plain launch is normal mode with the default data directory")
func plainLaunch() {
    let config = resolve([:])
    #expect(config == LaunchConfiguration(mode: .normal, dataDirectory: defaultDir))
    #expect(!config.isTesting)
    #expect(!config.usesInMemoryKeychain)
    #expect(config.animationsEnabled)
}

@Test("UI-test mode isolates state and turns animations off")
func uiTestMode() {
    let config = resolve(["BISON_UI_TEST": "1", "BISON_DATA_DIR": "/tmp/x", "BISON_TEST_MONGODB_URI": "mongodb://h:1"])
    #expect(config.mode == .uiTest)
    #expect(config.dataDirectory.path == "/tmp/x")
    #expect(config.testMongoDBURI == "mongodb://h:1")
    #expect(config.usesInMemoryKeychain && !config.animationsEnabled)
}

@Test("QA mode keeps animations on; UI-test wins when both are set")
func qaMode() {
    #expect(resolve(["BISON_QA": "1"]).mode == .qa)
    #expect(resolve(["BISON_QA": "1"]).animationsEnabled)
    #expect(resolve(["BISON_QA": "1", "BISON_UI_TEST": "1"]).mode == .uiTest)
}

@Test("empty hook values are ignored")
func emptyValuesIgnored() {
    let config = resolve(["BISON_DATA_DIR": "", "BISON_TEST_MONGODB_URI": ""])
    #expect(config.dataDirectory == defaultDir)
    #expect(config.testMongoDBURI == nil)
}

@Test("release builds ignore every test hook but still detect MCP launches")
func releaseIgnoresHooks() {
    let config = resolve(
        [
            "BISON_UI_TEST": "1", "BISON_DATA_DIR": "/tmp/evil", "BISON_TEST_MONGODB_URI": "mongodb://evil",
            "BISON_SAMPLE_CATALOG": "1",
        ],
        args: ["Tallhorn", LaunchConfiguration.launchedByMCPArgument], hooks: false)
    #expect(config == LaunchConfiguration(mode: .normal, dataDirectory: defaultDir, launchedByMCP: true))
}

@Test("BISON_PRO changes nothing about a launch", .spec("FREE-01"), arguments: ["locked", "unlocked"])
func purchaseHookIsIgnored(value: String) {
    for base in [[:], ["BISON_QA": "1"], ["BISON_SAMPLE_CATALOG": "1"]] {
        #expect(resolve(base.merging(["BISON_PRO": value]) { $1 }) == resolve(base))
    }
}

@Test("the MCP launch argument is detected")
func mcpLaunch() {
    #expect(resolve([:], args: ["Tallhorn", "--launched-by-mcp"]).launchedByMCP)
    #expect(!resolve([:]).launchedByMCP)
}

@Test("defaults point at Application Support and Debug builds honour hooks")
func defaults() {
    #expect(LaunchConfiguration.defaultDataDirectory.path.hasSuffix("Application Support/Bison"))
    #expect(LaunchConfiguration.isDebugBuild)  // tests always build Debug
    #expect(LaunchConfiguration.resolve().dataDirectory.lastPathComponent.isEmpty == false)
}

@Test("sample catalog demo mode is opt-in")
func sampleCatalogFlag() {
    #expect(resolve(["BISON_SAMPLE_CATALOG": "1"]).usesSampleCatalog)
    #expect(!resolve([:]).usesSampleCatalog)
}

@Test("agent access can be switched on at launch only in test/QA mode, with a long token and a port")
func agentAccessHook() {
    let token = String(repeating: "t", count: 40)
    let hooked = resolve([
        "BISON_QA": "1", "BISON_QA_AGENTS_TOKEN": token, "BISON_QA_AGENTS_PORT": "47100",
        "BISON_QA_AGENT_CONFIRMATION": "never",
    ])
    #expect(hooked.agentAccess == AgentAccessHook(token: token, port: 47100, confirmation: .never))
    #expect(
        resolve(["BISON_QA": "1", "BISON_QA_AGENTS_TOKEN": token, "BISON_QA_AGENTS_PORT": "1"]).agentAccess?
            .confirmation == .always)
    // Not in a normal launch, not with a short token, not without a port.
    #expect(resolve(["BISON_QA_AGENTS_TOKEN": token, "BISON_QA_AGENTS_PORT": "47100"]).agentAccess == nil)
    #expect(
        resolve(["BISON_QA": "1", "BISON_QA_AGENTS_TOKEN": "short", "BISON_QA_AGENTS_PORT": "1"]).agentAccess == nil)
    #expect(resolve(["BISON_QA": "1", "BISON_QA_AGENTS_TOKEN": token]).agentAccess == nil)
}

@Test("the agent hook seeds one connection per level and turns agent access on with the given token")
func agentAccessComposition() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-hook-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let token = String(repeating: "a", count: 40)
    let configuration = LaunchConfiguration(
        mode: .qa, dataDirectory: directory, testMongoDBURI: "mongodb://127.0.0.1:1",
        agentAccess: AgentAccessHook(token: token, port: 0, confirmation: .never))
    let environment = AppEnvironment.live(configuration: configuration)
    let names = environment.workspace.connections.map(\.profile.name)
    #expect(
        names.prefix(7) == [
            "Test Cluster", "Agents: Blocked", "Agents: Show in App", "Agents: Read", "Agents: Read-Write",
            "Agents: Production", "Agents: Read-Only Connection",
        ])
    #expect(environment.agents.preferences.isEnabled && environment.agents.preferences.confirmation == .never)
    await environment.agents.apply()
    #expect(environment.agents.token == token)
    #expect(environment.agents.serverURL != nil)
    environment.agents.preferences.isEnabled = false
    await environment.agents.apply()
}

@Test(
    "release builds use the data-protection keychain, migrating from the login keychain; Debug stays on the login one")
func keychainChoice() throws {
    let release = try #require(AppEnvironment.liveKeychain(debug: false) as? MigratingKeychainClient)
    #expect((release.primary as? LiveKeychainClient)?.usesDataProtectionKeychain == true)
    #expect((release.legacy as? LiveKeychainClient)?.usesDataProtectionKeychain == false)
    #expect((AppEnvironment.liveKeychain(debug: true) as? LiveKeychainClient)?.usesDataProtectionKeychain == false)
}

@Test("query defaults come from the launch's preferences, so test runs never read the person's")
func queryDefaultsFollowLaunchPreferences() {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-prefs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = LaunchConfiguration(mode: .qa, dataDirectory: directory)
    configuration.defaults.set(17, forKey: PreferenceKey.queryTimeLimitSeconds)
    defer { configuration.defaults.removeObject(forKey: PreferenceKey.queryTimeLimitSeconds) }
    let environment = AppEnvironment.live(configuration: configuration)
    #expect(environment.workspace.queryDefaults().timeLimitSeconds == 17)
}

@Test("QA and UI-test runs without BISON_DATA_DIR use a scratch directory, never the real data")
func testModesNeverUseRealData() {
    #expect(resolve(["BISON_QA": "1"]).dataDirectory.lastPathComponent == "Bison-QA")
    #expect(resolve(["BISON_UI_TEST": "1"]).dataDirectory.lastPathComponent == "Bison-UITest")
    #expect(resolve(["BISON_QA": "1"]).dataDirectory != defaultDir)
    #expect(resolve([:]).dataDirectory == defaultDir)
}

@Test("a test run's preferences are one object, so Settings' changes reach every open view")
func onePreferencesObjectPerTestRun() {
    // QA F-M5-8: Settings and the main window each got their own instance, and the grid's font didn't follow.
    let configuration = LaunchConfiguration(
        mode: .qa, dataDirectory: URL(fileURLWithPath: NSTemporaryDirectory() + "bison-defaults-\(UUID().uuidString)"))
    #expect(configuration.defaults === configuration.defaults)
    #expect(
        LaunchConfiguration(mode: .normal, dataDirectory: URL(fileURLWithPath: "/")).defaults === UserDefaults.standard)
}

// MARK: - Update checks (UPD-03). These only read the address; nothing here asks it.

/// The Info dictionary of the downloaded app. `address` nil leaves the key out.
private func info(address: String? = "https://tallhorn.app/latest.json", version: String? = "1.3.0") -> [String: Any] {
    var info: [String: Any] = [:]
    info["TallhornLatestVersionURL"] = address
    info["CFBundleShortVersionString"] = version
    return info
}

@Test(
    "with hooks off, an address in the Info dictionary offers checks, and BISON_LATEST_VERSION changes nothing",
    .spec("UPD-03"), arguments: ["9.9.9", "9.9.9@99.0", "current", "error", "slow"])
func addressOffersChecksInAShippingBuild(hook: String) {
    let plain = resolve([:], info: info(), hooks: false)
    #expect(plain.latestVersionURL?.absoluteString == "https://tallhorn.app/latest.json")
    #expect(plain.appVersion?.description == "1.3.0")
    #expect(plain.latestVersionHook == nil)

    let environment = ["BISON_LATEST_VERSION": hook, "BISON_UI_TEST": "1", "BISON_QA": "1"]
    #expect(resolve(environment, info: info(), hooks: false) == plain)
}

@Test(
    "no address, or one that isn't https, offers no checks", .spec("UPD-03"),
    arguments: [
        // No key, the empty one of a build from source, and one whose build setting was never filled in.
        nil, "", "$(LATEST_VERSION_URL)",
        "http://tallhorn.app/latest.json", "HTTP://tallhorn.app/latest.json", "ftp://tallhorn.app/latest.json",
        "file:///latest.json", "httpsx://tallhorn.app/latest.json", "//tallhorn.app/latest.json",
        "tallhorn.app/latest.json",
    ] as [String?])
func otherAddressesOfferNoChecks(address: String?) {
    for hooks in [true, false] {
        let config = resolve([:], info: info(address: address), hooks: hooks)
        #expect(config.latestVersionURL == nil && config.latestVersionHook == nil)
        #expect(config.appVersion?.description == "1.3.0")
    }
}

@Test("a test or QA run ignores the address", .spec("UPD-03"), arguments: ["BISON_UI_TEST", "BISON_QA"])
func testRunsIgnoreTheAddress(mode: String) {
    let plain = resolve([mode: "1"], info: info())
    #expect(plain.latestVersionURL == nil && plain.latestVersionHook == nil)

    // With the hook too: what it answers must never come from the real address.
    let hooked = resolve([mode: "1", "BISON_LATEST_VERSION": "current"], info: info())
    #expect(hooked.latestVersionURL == nil && hooked.latestVersionHook == .current)
}

@Test("a normal launch of a Debug build reads the address and ignores the hook", .spec("UPD-03"))
func normalDebugLaunchIgnoresTheHook() {
    let config = resolve(["BISON_LATEST_VERSION": "9.9.9"], info: info())
    #expect(config.latestVersionHook == nil)
    #expect(config.latestVersionURL?.absoluteString == "https://tallhorn.app/latest.json")
}

@Test("a test or QA run reads each hook value", .spec("UPD-03"), arguments: ["BISON_UI_TEST", "BISON_QA"])
func readsEachHookValue(mode: String) throws {
    func hook(_ value: String) -> LatestVersionHook? {
        resolve([mode: "1", "BISON_LATEST_VERSION": value], info: info()).latestVersionHook
    }
    let newer = try #require(AppVersion("9.9.9"))
    #expect(hook("9.9.9") == .version(newer, minimumMacOS: nil))
    #expect(hook("9.9.9@99.0") == .version(newer, minimumMacOS: AppVersion("99.0")))
    #expect(hook("current") == .current)
    #expect(hook("error") == .error)
    #expect(hook("slow") == .slow)
}

@Test(
    "an unreadable hook value is no hook", .spec("UPD-03"),
    arguments: [
        "", "1", "9", "latest", "9.9.9 ", "9.9.9-beta", "9.9.9@", "@99.0", "@", "9.9.9@99", "9.9.9@macOS",
        "9.9.9@99.0@1.0", "current@99.0", "https://tallhorn.app/latest.json",
    ])
func unreadableHookValues(value: String) {
    let config = resolve(["BISON_UI_TEST": "1", "BISON_LATEST_VERSION": value], info: info())
    #expect(config == resolve(["BISON_UI_TEST": "1"], info: info()))
    #expect(config.latestVersionHook == nil)
}

@Test(
    "a version that can't be read is no version", .spec("UPD-03"), arguments: [nil, "", "1", "1.3.0-beta"] as [String?])
func unreadableRunningVersion(version: String?) {
    #expect(resolve([:], info: info(version: version), hooks: false).appVersion == nil)
}

nonisolated private let runnersVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

@Test(
    "a launch reads the running app's own Info dictionary unless it's given one", .spec("UPD-03"),
    .enabled(if: runnersVersion != nil, "the runner of a plain `swift test` has no version; Xcode's, in test.sh, has"))
func readsTheRunningAppsInfoDictionary() throws {
    let config = LaunchConfiguration.resolve(
        environment: [:], arguments: [], defaultDataDirectory: defaultDir, honourTestHooks: false)
    #expect(try #require(config.appVersion).description == runnersVersion)
    #expect(config.latestVersionURL == nil)
}
