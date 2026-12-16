import BisonTestSupport
import Darwin
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Testing

@testable import BisonFeatures

// Whether a launch offers update checks at all, what they ask (AC13 of the spec of UPD-01…03), and that
// launching starts none before the person agreed (AC1–AC3). The address here is a port on this Mac: a closed one, or
// one that only notes who connects.

/// Tells test runs that go on at the same time apart: the only one is 0. It's held until this process ends.
private let runNumber: Int = {
    var number = 0
    while true {
        let file = FileManager.default.temporaryDirectory.appending(path: "bison-updates-\(number).lock")
        let descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if descriptor < 0 || flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return number }
        close(descriptor)
        number += 1
    }
}()

/// A launch on a data folder of the test's own, and so on preferences of its own.
///
/// These are real preferences, and macOS keeps an empty file of each for good. So the folder is named after the test
/// and its argument, not by chance: every run writes the same few files again instead of leaving new ones.
private struct TestLaunch {
    let folder: URL

    init(_ argument: String? = nil, test: String = #function) {
        let name = "bison-updates-\(runNumber)-\(test)\(argument.map { "-\($0)" } ?? "")"
        folder = FileManager.default.temporaryDirectory.appending(
            path: name.replacingOccurrences(of: "/", with: "_"), directoryHint: .isDirectory)
        // What a run that crashed may have left.
        remove()
    }

    /// What a shipping build resolves. Only its mode is changed, afterwards: a normal launch uses the person's own
    /// preferences and Keychain, which no test may touch.
    func shipping(info: [String: Any], environment: [String: String] = [:]) -> LaunchConfiguration {
        var configuration = LaunchConfiguration.resolve(
            environment: environment, arguments: ["Tallhorn"], infoDictionary: info, defaultDataDirectory: folder,
            honourTestHooks: false)
        configuration.mode = .qa
        return configuration
    }

    /// What a QA run of a build with the address resolves, with or without `BISON_LATEST_VERSION`.
    func testRun(hook: String?) -> LaunchConfiguration {
        var environment = ["BISON_QA": "1", "BISON_DATA_DIR": folder.path]
        environment["BISON_LATEST_VERSION"] = hook
        return LaunchConfiguration.resolve(
            environment: environment, arguments: ["Tallhorn"], infoDictionary: withAddress,
            defaultDataDirectory: folder, honourTestHooks: true)
    }

    /// What this launch's preferences hold about updates.
    var savedUpdateKeys: [String] {
        LaunchConfiguration(mode: .qa, dataDirectory: folder).defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("updates.") }.sorted()
    }

    func remove() {
        let defaults = LaunchConfiguration(mode: .qa, dataDirectory: folder).defaults
        for key in savedUpdateKeys { defaults.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: folder)
    }
}

private let address = "https://127.0.0.1:1/latest.json"
private let withAddress: [String: Any] = [
    "TallhornLatestVersionURL": address, "CFBundleShortVersionString": "1.3.0",
]

/// A check's answer, or why it got none.
private func answer(of client: any LatestReleaseClient) async -> Result<LatestRelease, UpdateCheckError> {
    do {
        return .success(try await client.latest())
    } catch {
        return .failure(error)
    }
}

// MARK: - Without an address

@Test(
    "without an address there is no updates model and none of the three keys is written", .spec("UPD-03"),
    arguments: ["", "http://127.0.0.1:1/latest.json", nil] as [String?])
func noAddressNoUpdates(address: String?) {
    let launch = TestLaunch(address)
    defer { launch.remove() }
    var info: [String: Any] = ["CFBundleShortVersionString": "1.3.0"]
    info["TallhornLatestVersionURL"] = address
    // The hook is set too: a shipping build ignores it. The second launch is the one that would ask the question.
    let configuration = launch.shipping(info: info, environment: ["BISON_LATEST_VERSION": "9.9.9"])
    for _ in 1...2 {
        #expect(AppEnvironment.live(configuration: configuration).updates == nil)
    }
    for key in ["updates.hasLaunched", "updates.checksDaily", "updates.lastCheck"] {
        #expect(configuration.defaults.object(forKey: key) == nil, "\(key)")
    }
    #expect(launch.savedUpdateKeys == [])
}

@Test(
    "a test run of a build with the address has no updates model without a readable hook", .spec("UPD-03"),
    arguments: [nil, "", "newest"] as [String?])
func testRunWithoutHookHasNoUpdates(hook: String?) {
    let launch = TestLaunch(hook)
    defer { launch.remove() }
    for _ in 1...2 {
        #expect(AppEnvironment.live(configuration: launch.testRun(hook: hook)).updates == nil)
    }
    #expect(launch.savedUpdateKeys == [])
}

@Test("an address without a readable running version offers no checks", .spec("UPD-03"))
func noRunningVersionNoUpdates() {
    let launch = TestLaunch()
    defer { launch.remove() }
    let configuration = launch.shipping(info: ["TallhornLatestVersionURL": address])
    #expect(configuration.latestVersionURL != nil)
    #expect(AppEnvironment.live(configuration: configuration).updates == nil)
}

// MARK: - With an address

@Test(
    "with hooks off, a build with the address offers checks of that address, whatever BISON_LATEST_VERSION says",
    .spec("UPD-03"), arguments: [nil, "9.9.9", "error"] as [String?])
func addressOffersChecks(hook: String?) throws {
    let launch = TestLaunch(hook)
    defer { launch.remove() }
    var environment: [String: String] = [:]
    environment["BISON_LATEST_VERSION"] = hook
    let configuration = launch.shipping(info: withAddress, environment: environment)
    var opened: [URL] = []
    let updates = try #require(AppEnvironment.live(configuration: configuration, open: { opened.append($0) }).updates)

    #expect(updates.currentVersion.description == "1.3.0")
    let system = ProcessInfo.processInfo.operatingSystemVersion
    #expect(
        updates.systemVersion.description == "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
    #expect(updates.defaults === configuration.defaults)

    // Launching opens nothing; Download's page reaches the browser.
    #expect(opened == [])
    updates.download()
    #expect(opened.map(\.absoluteString) == ["https://tallhorn.app/download"])
}

// The version must not slip into it ("Tallhorn/1.3.0"): a check says nothing about the person's copy (AC11). The
// client's own tests prove that it sends the name it's given as it is. It keeps both values private, and the only
// other way to see them is a server with a certificate this Mac trusts, so this reads them by reflection.
@Test("the app's check asks the Info dictionary's address and calls itself Tallhorn, no more", .spec("UPD-02"))
func liveClientSaysTallhorn() throws {
    let launch = TestLaunch()
    defer { launch.remove() }
    let updates = try #require(AppEnvironment.live(configuration: launch.shipping(info: withAddress)).updates)
    let client = Mirror(reflecting: try #require(updates.client as? HTTPLatestReleaseClient))
    #expect(try #require(client.descendant("userAgent") as? String) == "Tallhorn")
    #expect(try #require(client.descendant("url") as? URL).absoluteString == address)
}

/// A port on this Mac that answers nobody and counts who connects.
private final class SilentServer {
    private let listener = LocalSockets.listener()
    private var connections: [Int32] = []

    init() { _ = fcntl(listener.fd, F_SETFL, O_NONBLOCK) }

    var address: String { "https://127.0.0.1:\(listener.port)/latest.json" }

    /// Connections made so far. They're kept open, so that nobody has a reason to connect again.
    var connectionCount: Int {
        while case let connection = accept(listener.fd, nil, nil), connection >= 0 { connections.append(connection) }
        return connections.count
    }

    func stop() { for descriptor in connections + [listener.fd] { close(descriptor) } }
}

@Test(
    "with an address, the first two launches ask it nothing and save only that there was one",
    .spec("UPD-02"), .timeLimit(.minutes(3)))
func launchesAskNothingBeforeAYes() async throws {
    let launch = TestLaunch()
    let website = SilentServer()
    let elsewhere = SilentServer()
    defer {
        launch.remove()
        website.stop()
        elsewhere.stop()
    }
    func start() throws -> UpdatesModel {
        let configuration = launch.shipping(info: [
            "TallhornLatestVersionURL": website.address, "CFBundleShortVersionString": "1.3.0",
        ])
        return try #require(
            AppEnvironment.live(configuration: configuration, open: { Issue.record("a browser was opened at \($0)") })
                .updates)
    }
    for notice in [nil, UpdatesModel.Notice.question] {
        let updates = try start()
        #expect(updates.notice == notice)
        #expect(!updates.checksDaily)
        // The same kind of request, made later and to another port, has arrived; one the launch made would have too.
        let url = try #require(URL(string: elsewhere.address))
        let client = try HTTPLatestReleaseClient(url: url, userAgent: "Tallhorn")
        let before = elsewhere.connectionCount
        let request = Task { await answer(of: client) }
        try await waitWhile { elsewhere.connectionCount == before }
        request.cancel()
        #expect(await request.value == .failure(.cancelled))
        #expect(website.connectionCount == 0)
        #expect(updates.notice == notice)
        #expect(launch.savedUpdateKeys == ["updates.hasLaunched"])
    }

    // After a yes, launching is enough: the server above would have noticed.
    launch.shipping(info: [:]).defaults.set(true, forKey: "updates.checksDaily")
    let updates = try start()
    #expect(updates.notice == nil)
    try await waitWhile { website.connectionCount == 0 }
    #expect(!updates.isChecking)
}

// MARK: - With the hook

@Test(
    "with the hook, the second launch asks the question, and a yes is remembered", .spec("UPD-02"),
    .timeLimit(.minutes(3)))
func hookAsksOnTheSecondLaunch() async throws {
    let launch = TestLaunch()
    defer { launch.remove() }
    func start() throws -> UpdatesModel {
        try #require(AppEnvironment.live(configuration: launch.testRun(hook: "9.9.9")).updates)
    }
    #expect(try start().notice == nil)
    #expect(launch.savedUpdateKeys == ["updates.hasLaunched"])

    let second = try start()
    #expect(second.notice == .question)
    second.answer(checkDaily: true)
    try await waitUntil { second.notice != nil }
    let newer = try #require(AppVersion("9.9.9"))
    #expect(second.notice == .available(newer))
    #expect(launch.savedUpdateKeys == ["updates.checksDaily", "updates.hasLaunched", "updates.lastCheck"])

    // The real preferences give back the yes and the date: no question, and no check for another day.
    let third = try start()
    #expect(third.checksDaily)
    await settle()
    #expect(third.notice == nil)
}

@Test(
    "with the hook, Download opens nothing", .spec("UPD-03"), .timeLimit(.minutes(3)),
    arguments: ["9.9.9", "9.9.9@99.0", "current", "error", "slow"])
func hookOpensNothing(hook: String) async throws {
    let launch = TestLaunch(hook)
    defer { launch.remove() }
    var opened: [URL] = []
    let environment = AppEnvironment.live(configuration: launch.testRun(hook: hook), open: { opened.append($0) })
    let updates = try #require(environment.updates)
    if hook != "slow" {  // which answers never
        await updates.checkNow()
        try #require(updates.notice != nil)
    }
    updates.download()
    #expect(opened == [])
    // It still closes the strip, as it does in the app.
    #expect(updates.notice == nil)
}

@Test(
    "with the hook, a check answers what its value says and asks no address", .spec("UPD-03"), .timeLimit(.minutes(3)),
    arguments: [("9.9.9", "9.9.9", nil), ("9.9.9@99.0", "9.9.9", "99.0"), ("current", "1.3.0", nil)]
        as [(String, String, String?)])
func hookAnswers(hook: String, version: String, minimumMacOS: String?) async throws {
    let launch = TestLaunch(hook)
    defer { launch.remove() }
    let updates = try #require(AppEnvironment.live(configuration: launch.testRun(hook: hook)).updates)
    try #require(!(updates.client is HTTPLatestReleaseClient))
    #expect(updates.currentVersion.description == "1.3.0")

    let release = try await updates.client.latest()
    // The texts, which the app shows: 1.4 and 1.4.0 are equal.
    #expect(release.version.description == version)
    #expect(release.minimumMacOS?.description == minimumMacOS)
}

@Test("with the hook's error, a check fails, and not as a cancelled one", .spec("UPD-03"), .timeLimit(.minutes(3)))
func hookFails() async throws {
    let launch = TestLaunch()
    defer { launch.remove() }
    let updates = try #require(AppEnvironment.live(configuration: launch.testRun(hook: "error")).updates)
    try #require(!(updates.client is HTTPLatestReleaseClient))
    guard case .failure(let error) = await answer(of: updates.client) else {
        Issue.record("the check got an answer")
        return
    }
    // A cancelled check is never shown as a failure, and this one is there to be shown.
    #expect(error != .cancelled)
}

@Test("with the hook's slow, a check gets no answer until it's cancelled", .spec("UPD-03"), .timeLimit(.minutes(3)))
func hookNeverAnswers() async throws {
    let launch = TestLaunch()
    defer { launch.remove() }
    let updates = try #require(AppEnvironment.live(configuration: launch.testRun(hook: "slow")).updates)
    try #require(!(updates.client is HTTPLatestReleaseClient))
    var isAnswered = false
    let check = Task {
        let result = await answer(of: updates.client)
        isAnswered = true
        return result
    }
    // Turns enough for a client that answers at once to have done so.
    for _ in 1...100 { await Task.yield() }
    #expect(!isAnswered)
    check.cancel()
    #expect(await check.value == .failure(.cancelled))
}
