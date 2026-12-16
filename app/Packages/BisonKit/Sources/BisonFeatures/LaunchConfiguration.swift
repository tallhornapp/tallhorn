import BisonDomain
import Foundation
import SuiteUpdates

/// Agent access switched on at launch for QA, E2E and pen tests (Debug + test/QA mode only): a known token and port,
/// and the confirmation setting. With a test MongoDB URI, one seeded connection per agent level is added too.
public struct AgentAccessHook: Sendable, Equatable {
    public var token: String
    public var port: UInt16
    public var confirmation: AgentConfirmationSetting

    public init(token: String, port: UInt16, confirmation: AgentConfirmationSetting = .always) {
        self.token = token
        self.port = port
        self.confirmation = confirmation
    }
}

/// What a check for a newer version finds in a test or QA run (`BISON_LATEST_VERSION`), which never contacts the real
/// address.
public enum LatestVersionHook: Sendable, Equatable {
    /// `9.9.9`, or `9.9.9@99.0` for a version that needs that macOS.
    case version(AppVersion, minimumMacOS: AppVersion?)
    /// `current`: the running version is the newest.
    case current
    /// `error`: the check fails.
    case error
    /// `slow`: the check never gets an answer.
    case slow

    /// Nil for anything else.
    init?(_ text: String) {
        switch text {
        case "current": self = .current
        case "error": self = .error
        case "slow": self = .slow
        default:
            let parts = text.components(separatedBy: "@")
            guard parts.count <= 2, let version = AppVersion(parts[0]) else { return nil }
            guard parts.count == 2 else {
                self = .version(version, minimumMacOS: nil)
                return
            }
            guard let minimum = AppVersion(parts[1]) else { return nil }
            self = .version(version, minimumMacOS: minimum)
        }
    }
}

/// How this process was launched, resolved once at startup from the environment, the arguments and the Info.plist.
///
/// The test/QA hooks (`BISON_DATA_DIR`, `BISON_QA`, `BISON_UI_TEST`, `BISON_TEST_MONGODB_URI`, `BISON_SAMPLE_CATALOG`,
/// `BISON_LATEST_VERSION`) are honoured only in Debug builds, so a shipping app can't be redirected by its environment.
public struct LaunchConfiguration: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case normal
        /// Manual QA (`BISON_QA=1`): isolated state, real UI timing.
        case qa
        /// Automated UI tests (`BISON_UI_TEST=1`): isolated state, animations off.
        case uiTest
    }

    public var mode: Mode
    public var dataDirectory: URL
    public var testMongoDBURI: String?
    /// Debug demo mode (`BISON_SAMPLE_CATALOG=1`): an in-memory catalog instead of a real server.
    public var usesSampleCatalog: Bool
    /// Started by the `bison-mcp` helper: begin as an accessory app (no Dock icon) until a window is needed.
    public var launchedByMCP: Bool
    /// `BISON_QA_AGENTS_TOKEN` / `_PORT` / `BISON_QA_AGENT_CONFIRMATION`: agent access on from launch (tests only).
    public var agentAccess: AgentAccessHook?
    /// The file that names the newest version (Info.plist's `TallhornLatestVersionURL`). Only the downloaded app has it:
    /// without it, as in builds from source, there is no update check (UPD-03). Always `https`, and always nil in test
    /// and QA runs.
    public var latestVersionURL: URL?
    /// The running version, from the Info.plist.
    public var appVersion: AppVersion?
    /// `BISON_LATEST_VERSION`: update checks with a made-up answer (tests only).
    public var latestVersionHook: LatestVersionHook?

    public var isTesting: Bool { mode != .normal }
    public var usesInMemoryKeychain: Bool { isTesting }

    /// Preferences: the standard domain normally; a suite per data directory in test/QA runs, so they never
    /// read or change the person's real settings.
    public var defaults: UserDefaults {
        guard isTesting else { return .standard }
        // Deterministic (hashValue changes every launch), so relaunches in a test keep their preferences.
        let name = dataDirectory.path.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }
            .joined()
        return Self.suite(named: "app.tallhorn.test.\(name.suffix(120))")
    }

    /// One instance per suite, so the main window and Settings observe the same object: each `@AppStorage` watches
    /// the instance it was given, and one made per access missed changes made through another (QA F-M5-8: Settings
    /// changed the data font size and the open grid didn't follow).
    private static var suites: [String: UserDefaults] = [:]

    static func suite(named name: String) -> UserDefaults {
        if let suite = suites[name] { return suite }
        let suite = UserDefaults(suiteName: name) ?? .standard
        suites[name] = suite
        return suite
    }
    public var animationsEnabled: Bool { mode != .uiTest }

    public init(
        mode: Mode, dataDirectory: URL, testMongoDBURI: String? = nil, usesSampleCatalog: Bool = false,
        launchedByMCP: Bool = false, agentAccess: AgentAccessHook? = nil, latestVersionURL: URL? = nil,
        appVersion: AppVersion? = nil, latestVersionHook: LatestVersionHook? = nil
    ) {
        self.agentAccess = agentAccess
        self.latestVersionURL = latestVersionURL
        self.appVersion = appVersion
        self.latestVersionHook = latestVersionHook
        self.mode = mode
        self.dataDirectory = dataDirectory
        self.testMongoDBURI = testMongoDBURI
        self.usesSampleCatalog = usesSampleCatalog
        self.launchedByMCP = launchedByMCP
    }

    public static let launchedByMCPArgument = "--launched-by-mcp"

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:],
        defaultDataDirectory: URL = LaunchConfiguration.defaultDataDirectory,
        honourTestHooks: Bool = LaunchConfiguration.isDebugBuild
    ) -> LaunchConfiguration {
        let launchedByMCP = arguments.contains(launchedByMCPArgument)
        let appVersion = (infoDictionary["CFBundleShortVersionString"] as? String).flatMap { AppVersion($0) }
        // Empty in every build but the downloaded one (project.yml, LATEST_VERSION_URL).
        let latestVersionURL = (infoDictionary["TallhornLatestVersionURL"] as? String).flatMap { URL(string: $0) }
            .flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
        guard honourTestHooks else {
            return LaunchConfiguration(
                mode: .normal, dataDirectory: defaultDataDirectory, launchedByMCP: launchedByMCP,
                latestVersionURL: latestVersionURL, appVersion: appVersion)
        }
        let mode: Mode =
            environment["BISON_UI_TEST"] == "1" ? .uiTest : environment["BISON_QA"] == "1" ? .qa : .normal
        let dataDirectory = environment["BISON_DATA_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        // Only in test/QA mode, where the keychain and preferences are isolated from the person's real ones.
        var agentAccess: AgentAccessHook?
        if mode != .normal, let token = environment["BISON_QA_AGENTS_TOKEN"], token.count >= 32,
            let port = environment["BISON_QA_AGENTS_PORT"].flatMap(UInt16.init)
        {
            agentAccess = AgentAccessHook(
                token: token, port: port,
                confirmation: environment["BISON_QA_AGENT_CONFIRMATION"].flatMap(AgentConfirmationSetting.init)
                    ?? .always)
        }
        // Test and QA runs never fall back to the person's real data: without BISON_DATA_DIR they get a scratch
        // directory (stable per mode, so relaunches keep their state).
        let fallback =
            mode == .normal
            ? defaultDataDirectory
            : FileManager.default.temporaryDirectory.appendingPathComponent(
                mode == .qa ? "Tallhorn-QA" : "Tallhorn-UITest", isDirectory: true)
        return LaunchConfiguration(
            mode: mode,
            dataDirectory: dataDirectory ?? fallback,
            testMongoDBURI: environment["BISON_TEST_MONGODB_URI"].flatMap { $0.isEmpty ? nil : $0 },
            usesSampleCatalog: environment["BISON_SAMPLE_CATALOG"] == "1",
            launchedByMCP: launchedByMCP, agentAccess: agentAccess,
            // A test or QA run contacts nobody: only its hook offers checks.
            latestVersionURL: mode == .normal ? latestVersionURL : nil,
            appVersion: appVersion,
            latestVersionHook: mode == .normal
                ? nil : environment["BISON_LATEST_VERSION"].flatMap(LatestVersionHook.init)
        )
    }

    /// `~/Library/Application Support/Tallhorn`, inside the app's own container in the sandboxed Release build. There's no
    /// app-group container: the app has no helper to share data with (ADR 0016).
    public static var defaultDataDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Tallhorn", isDirectory: true)
    }

    public static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }
}
