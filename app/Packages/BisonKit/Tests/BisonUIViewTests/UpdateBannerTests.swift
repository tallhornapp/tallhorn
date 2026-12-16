import AppKit
import BSONCore
import BisonAXID
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Foundation
import MCPAudit
import SuiteKeychain
import SuiteStorage
import SuiteTestSupport
import SuiteUpdates
import SwiftUI
import Testing

@testable import BisonUI

// The strip that asks about daily checks and answers Check for Updates…, and the command itself (§ What the person
// sees, AC2–AC4, AC7, AC9, AC10, AC13, AC18 and AC20 of the spec of UPD-01…03). The texts are the
// spec's, word for word. How the strips look is in `MainWindowSnapshotTests`. Nothing here asks tallhorn.app, opens a
// browser or leaves an update preference file.

/// The strips of the spec's table: the question, a menu check that takes its time, and what one can end in. 1.3.0 is
/// running, on macOS 27.2.
enum UpdateStripCase: String, CaseIterable {
    case updateQuestion, updateChecking, updateAvailable, updateNewest, updateNeedsSystem, updateFailed

    /// The strips that say what a check found.
    nonisolated static let answers: [Self] = [.updateAvailable, .updateNewest, .updateNeedsSystem, .updateFailed]

    /// What the server answers until the strip shows. The question shows before anything is asked, and Checking… only
    /// while this answer is held back.
    var script: [UpdateAnswer] {
        get throws {
            switch self {
            case .updateQuestion: []
            case .updateChecking, .updateAvailable: [try published("1.4.0")]
            case .updateNewest: [try published("1.3.0")]
            case .updateNeedsSystem: [try published("2.0.0", needing: "28.0")]
            case .updateFailed: [.failure(.status(404))]
            }
        }
    }

    var texts: [String] {
        switch self {
        case .updateQuestion:
            [
                "Check for new versions once a day?",
                "Tallhorn asks tallhorn.app for the newest version number and sends nothing about you or your data. "
                    + "Cloudflare and GitHub, which serve the answer, see your IP address.",
            ]
        case .updateChecking: ["Checking for a new version…"]
        case .updateAvailable:
            [
                "Tallhorn 1.4.0 is available",
                "You have 1.3.0. Download it, quit Tallhorn, then replace the app in your Applications folder.",
            ]
        case .updateNewest: ["Tallhorn 1.3.0 is the newest version"]
        case .updateNeedsSystem: ["Tallhorn 2.0.0 needs macOS 28.0 or later", "You have 1.3.0."]
        case .updateFailed: ["Couldn't check for a new version", "Check your network, then try again."]
        }
    }

    /// Each button's identifier and label, from left to right.
    var buttons: [[String]] {
        switch self {
        case .updateQuestion: [[AXID.Updates.dontCheck, "Don't Check"], [AXID.Updates.checkDaily, "Check Daily"]]
        case .updateChecking: [[AXID.Updates.cancel, "Cancel"]]
        case .updateAvailable: [[AXID.Updates.later, "Later"], [AXID.Updates.download, "Download…"]]
        case .updateNewest, .updateNeedsSystem: [[AXID.Updates.dismiss, "Dismiss"]]
        case .updateFailed: [[AXID.Updates.tryAgain, "Try Again"], [AXID.Updates.dismiss, "Dismiss"]]
        }
    }

    /// The button that closes the strip of an answer, and does nothing else.
    var closingButton: String { self == .updateAvailable ? AXID.Updates.later : AXID.Updates.dismiss }

    /// A model that shows this strip: one that asks, one whose menu check gets no answer, or one whose menu check has
    /// just ended in it.
    func shown() async throws -> UpdatesModel {
        let client = StrictClient(try script)
        if self == .updateQuestion { return try askingModel(client) }
        let clock = TestClock()
        let updates = try updatesModel(client, clock: clock)
        if self == .updateChecking {
            client.suspend()
            _ = try await SlowCheck.start(updates, clock)
        } else {
            await updates.checkNow()
        }
        return updates
    }
}

/// Someone who chose Check for Updates…, and 300 ms later still has no answer.
final class SlowCheck {
    private(set) var isOver = false

    /// Returns once the strip says that it's checking, which takes a client that holds its answer back.
    static func start(_ updates: UpdatesModel, _ clock: TestClock) async throws -> SlowCheck {
        let check = SlowCheck()
        Task {
            await updates.checkNow()
            check.isOver = true
        }
        try await waitWhile { clock.pendingSleepCount == 0 }
        clock.advance(by: .milliseconds(300))
        try await waitUntil { updates.notice == .checking }
        return check
    }

    /// Waits for its end: an answer, or the request being stopped.
    func end() async throws { try await waitWhile { !isOver } }
}

func published(_ version: String, needing macOS: String? = nil) throws -> UpdateAnswer {
    .success(
        LatestRelease(
            version: try #require(AppVersion(version)), minimumMacOS: try macOS.map { try #require(AppVersion($0)) }))
}

/// The date on the Mac. It moves only when a test moves it, as the clock does.
final class MacDate { var now = Date(timeIntervalSince1970: 1_800_000_000) }

func updatesModel(
    _ client: any LatestReleaseClient, defaults: UserDefaults = InMemoryDefaults(), date: MacDate = MacDate(),
    clock: TestClock = TestClock(),
    open: @escaping (URL) -> Void = { Issue.record("a browser was opened at \($0)") }
) throws -> UpdatesModel {
    UpdatesModel(
        client: client, currentVersion: try #require(AppVersion("1.3.0")),
        systemVersion: try #require(AppVersion("27.2")), defaults: defaults, now: { date.now }, clock: clock, open: open
    )
}

/// The model of a second launch: it asks about daily checks, and nobody has answered yet. Unless the test allows some,
/// a request fails it.
func askingModel(
    _ client: any LatestReleaseClient = StrictClient(), defaults: InMemoryDefaults = InMemoryDefaults(),
    date: MacDate = MacDate(), clock: TestClock = TestClock()
) throws -> UpdatesModel {
    defaults.set(true, forKey: "updates.hasLaunched")
    let updates = try updatesModel(client, defaults: defaults, date: date, clock: clock)
    updates.start()
    try #require(updates.notice == .question)
    return updates
}

/// Gives everything that could run its turn: enough of them for a request that mustn't be made to be made.
func letOthersRun() async { for _ in 1...100 { await Task.yield() } }

/// The strip with room under it, at the detail column's narrowest unless the test wants another width.
func hostStrip(_ updates: UpdatesModel, width: CGFloat = MainWindowLayout.detailMinWidth) async -> NSView {
    await hostView(
        UpdateBanner(updates: updates).frame(maxHeight: .infinity, alignment: .top),
        size: CGSize(width: width, height: 160))
}

private func buttons(in host: NSView) -> [HostedElement] {
    hostedElements(in: host).filter { $0.role == NSAccessibility.Role.button.rawValue }
}

/// The strip's buttons, from left to right, as `UpdateStripCase.buttons` lists them.
private func buttonNames(in host: NSView) -> [[String]] {
    buttons(in: host).sorted { $0.frame.minX < $1.frame.minX }.map { [$0.identifier, $0.label] }
}

private func texts(in host: NSView) -> [String] {
    hostedElements(in: host).filter { $0.role == NSAccessibility.Role.staticText.rawValue }.map(\.text)
}

// MARK: - The strip

@Test(
    "each strip says what the spec says, with its buttons in order, each with a label", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)), arguments: UpdateStripCase.allCases)
func stripTextsAndButtons(strip: UpdateStripCase) async throws {
    let host = await hostStrip(try await strip.shown())
    // All of its text: the failure says nothing of the status the server sent.
    #expect(texts(in: host) == strip.texts)
    #expect(buttonNames(in: host) == strip.buttons)
    #expect(buttons(in: host).allSatisfy { $0.isEnabled })
    // VoiceOver hears which strip it is in, and no symbol or spinner without a name.
    #expect(hostedElement(AXID.Updates.banner, in: host)?.label == strip.texts[0])
    #expect(!hostedElements(in: host).contains { $0.role == NSAccessibility.Role.image.rawValue && $0.text.isEmpty })
    let spinners = [NSAccessibility.Role.busyIndicator, .progressIndicator].map(\.rawValue)
    #expect(!hostedElements(in: host, spokenOnly: true).contains { spinners.contains($0.role) && $0.label.isEmpty })
}

@Test("with nothing to say there is no strip, and it takes no space", .spec("UPD-01"), .timeLimit(.minutes(3)))
func noStripWithoutNotice() async throws {
    let updates = try updatesModel(FakeLatestReleaseClient([try published("1.4.0")]))
    let room = CGSize(width: MainWindowLayout.detailMinWidth, height: 2_000)
    func height() -> CGFloat {
        NSHostingController(rootView: UpdateBanner(updates: updates)).sizeThatFits(in: room).height
    }
    let host = await hostStrip(updates)
    #expect(hostedElement(AXID.Updates.banner, in: host) == nil)
    #expect(texts(in: host) == [] && buttons(in: host).isEmpty)
    #expect(height() == 0)

    await updates.checkNow()
    await settle(host)
    #expect(hostedElement(AXID.Updates.banner, in: host) != nil)
    #expect(height() > 20)
}

@Test(
    "Download… opens exactly https://tallhorn.app/download and closes the strip", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func downloadButton() async throws {
    var opened: [String] = []
    let client = FakeLatestReleaseClient([try published("1.4.0")])
    let updates = try updatesModel(client) { opened.append($0.absoluteString) }
    await updates.checkNow()
    let host = await hostStrip(updates)
    #expect(opened == [])
    press(AXID.Updates.download, in: host)
    #expect(opened == ["https://tallhorn.app/download"])
    await settle(host)
    #expect(hostedElement(AXID.Updates.banner, in: host) == nil)
    #expect(client.callCount == 1)
}

@Test(
    "Later and Dismiss close the strip, and neither opens a page nor asks again", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: UpdateStripCase.answers)
func closingButtons(strip: UpdateStripCase) async throws {
    let client = FakeLatestReleaseClient(try strip.script)
    let updates = try updatesModel(client)
    await updates.checkNow()
    let host = await hostStrip(updates)
    press(strip.closingButton, in: host)
    await settle(host)
    #expect(hostedElement(AXID.Updates.banner, in: host) == nil)
    #expect(updates.notice == nil)
    #expect(client.callCount == 1)
}

@Test(
    "Try Again runs one new check, however often it's pressed, and the strip then says what that found",
    .spec("UPD-01"), .timeLimit(.minutes(3)))
func tryAgainButton() async throws {
    let client = FakeLatestReleaseClient([.failure(.unreachable), try published("1.4.0"), .failure(.unreachable)])
    let updates = try updatesModel(client)
    await updates.checkNow()
    let host = await hostStrip(updates)
    client.suspend()
    press(AXID.Updates.tryAgain, in: host)
    try await waitWhile { client.callCount < 2 }
    await settle(host)
    // While it runs the strip stays. A second press must add nothing, whether or not the button takes one.
    #expect(texts(in: host) == UpdateStripCase.updateFailed.texts)
    if hostedElement(AXID.Updates.tryAgain, in: host)?.isEnabled == true { press(AXID.Updates.tryAgain, in: host) }
    await settle(host)

    client.resume()
    try await waitUntil { !updates.isChecking }
    await settle(host)
    #expect(texts(in: host) == UpdateStripCase.updateAvailable.texts)
    #expect(client.callCount == 2)
}

// MARK: - Checking for a new version…

@Test(
    "a check that takes over 300 ms says so, with Cancel, and then what it found", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: UpdateStripCase.answers)
func stripFollowsASlowCheck(strip: UpdateStripCase) async throws {
    let client = StrictClient(try strip.script)
    client.suspend()
    let clock = TestClock()
    let updates = try updatesModel(client, clock: clock)
    let host = await hostStrip(updates)
    let check = try await SlowCheck.start(updates, clock)
    await settle(host)
    #expect(texts(in: host) == UpdateStripCase.updateChecking.texts)
    #expect(buttonNames(in: host) == UpdateStripCase.updateChecking.buttons)

    client.resume()
    try await check.end()
    await settle(host)
    #expect(texts(in: host) == strip.texts)
    #expect(buttonNames(in: host) == strip.buttons)
    #expect(hostedElement(AXID.Updates.banner, in: host)?.label == strip.texts[0])
}

@Test(
    "Cancel stops the check, and the strip closes without a failure, or is the question again", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: [false, true])
func cancelButton(isAsking: Bool) async throws {
    let client = StrictClient([.failure(.unreachable), try published("1.4.0")])
    client.suspend()
    let defaults = InMemoryDefaults()
    let clock = TestClock()
    let updates =
        isAsking
        ? try askingModel(client, defaults: defaults, clock: clock)
        : try updatesModel(client, defaults: defaults, clock: clock)
    let host = await hostStrip(updates)
    let check = try await SlowCheck.start(updates, clock)
    await settle(host)
    #expect(texts(in: host) == UpdateStripCase.updateChecking.texts)

    press(AXID.Updates.cancel, in: host)
    #expect(!updates.isChecking)
    // Nobody lets this client answer: the check ends only because its request was stopped.
    try await check.end()
    let left = isAsking ? UpdateStripCase.updateQuestion.texts : []
    for _ in 1...2 {
        await settle(host)
        #expect(texts(in: host) == left)
        #expect((hostedElement(AXID.Updates.banner, in: host) != nil) == isAsking)
        // Nor does anything show a while later.
        clock.advance(by: .seconds(60))
        await letOthersRun()
    }
    #expect(client.callCount == 1)
    #expect(defaults.object(forKey: "updates.checksDaily") == nil)  // Cancel is no answer to the question

    // It was for that check only.
    client.resume()
    await updates.checkNow()
    await settle(host)
    #expect(texts(in: host) == UpdateStripCase.updateAvailable.texts)
}

// MARK: - The question

@Test(
    "Check Daily and Don't Check answer the question: one request after a yes, none after a no", .spec("UPD-02"),
    .timeLimit(.minutes(3)), arguments: [true, false])
func answeringTheQuestion(checkDaily: Bool) async throws {
    let client = StrictClient(checkDaily ? [try published("1.4.0")] : [])
    let defaults = InMemoryDefaults()
    let clock = TestClock()
    let updates = try askingModel(client, defaults: defaults, clock: clock)
    let host = await hostStrip(updates)
    await letOthersRun()
    // Showing the question saves no answer and asks the server nothing.
    #expect(defaults.savedKeys == ["updates.hasLaunched"] && client.callCount == 0)

    press(checkDaily ? AXID.Updates.checkDaily : AXID.Updates.dontCheck, in: host)
    // It closes with the press, not with the server's answer.
    #expect(updates.notice == nil)
    try #require(updates.checksDaily == checkDaily)
    #expect(defaults.object(forKey: "updates.checksDaily") as? Bool == checkDaily)

    if checkDaily { try await waitUntil { updates.notice != nil } }
    await letOthersRun()
    await settle(host)
    #expect(client.callCount == (checkDaily ? 1 : 0))
    #expect(texts(in: host) == (checkDaily ? UpdateStripCase.updateAvailable.texts : []))
    // After a yes the next check is already waiting for tomorrow. After a no nothing waits.
    if checkDaily { try await waitWhile { clock.pendingSleepCount == 0 } }
    #expect(clock.pendingSleepCount == (checkDaily ? 1 : 0))
}

// AC20, on screen.
@Test(
    "once a menu check's answer is closed, the strip is the question again", .spec("UPD-02"), .timeLimit(.minutes(3)),
    arguments: UpdateStripCase.answers)
func questionComesBack(strip: UpdateStripCase) async throws {
    let defaults = InMemoryDefaults()
    let updates = try askingModel(StrictClient(try strip.script), defaults: defaults)
    let host = await hostStrip(updates)
    await updates.checkNow()
    await settle(host)
    // The answer stands in front of the question: the strip says one thing at a time.
    #expect(texts(in: host) == strip.texts && buttonNames(in: host) == strip.buttons)

    press(strip.closingButton, in: host)
    await settle(host)
    #expect(texts(in: host) == UpdateStripCase.updateQuestion.texts)
    #expect(buttonNames(in: host) == UpdateStripCase.updateQuestion.buttons)
    #expect(defaults.object(forKey: "updates.checksDaily") == nil)  // closing an answer answers nothing
}

// MARK: - Return and Escape

/// A key that SwiftUI and AppKit give to a button: Return to the default one, Escape to Cancel.
private struct AnsweringKey {
    let characters: String
    let code: UInt16
    let shortcut: KeyboardShortcut

    static let all = [
        AnsweringKey(characters: "\r", code: 36, shortcut: .defaultAction),
        AnsweringKey(characters: "\u{1b}", code: 53, shortcut: .cancelAction),
    ]
}

/// Presses a key in `host`'s window as the keyboard does: it's offered to every button, and if none takes it, to the
/// text being typed. Returns whether a button took it.
@discardableResult
private func press(_ key: AnsweringKey, in host: NSView) throws -> Bool {
    let window = try #require(host.window)
    let event = try #require(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false,
            keyCode: key.code))
    if window.performKeyEquivalent(with: event) { return true }
    if window.firstResponder is NSText { window.sendEvent(event) }
    return false
}

/// AppKit's way to make a button the one that Return presses. It makes it the window's `defaultButtonCell`, which
/// SwiftUI's `keyboardShortcut(.defaultAction)` doesn't.
private struct AppKitDefaultButton: NSViewRepresentable {
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "Go", target: nil, action: nil)
        button.keyEquivalent = "\r"
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {}
}

// What the person types in the window below the strip ends in Return, and Escape closes a search: neither may download
// or dismiss anything, agree to anything, or stop a check.
@Test(
    "Return and Escape press no button of a strip", .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)),
    arguments: UpdateStripCase.allCases)
func noKeyAnswersAStrip(strip: UpdateStripCase) async throws {
    let updates = try await strip.shown()
    let host = await hostStrip(updates)
    for key in AnsweringKey.all {
        // This way of pressing does reach a button that has the key.
        var pressed = 0
        let control = await hostView(
            Button("Go") { pressed += 1 }.keyboardShortcut(key.shortcut), size: CGSize(width: 100, height: 40))
        try press(key, in: control)
        await settle(control)
        try #require(pressed == 1)

        let isTaken = try press(key, in: host)
        #expect(!isTaken)
        await settle(host)
        await letOthersRun()
        #expect(texts(in: host) == strip.texts)
    }
}

/// The strip in the window people see it in, and `extra` in the same window.
private struct WindowWithStrip<Extra: View>: View {
    let updates: UpdatesModel
    let workspace = WorkspaceModel(connector: InMemoryDatabaseConnector())
    @ViewBuilder let extra: Extra

    var body: some View {
        VStack(spacing: 0) {
            MainWindow(model: workspace, updates: updates)
            extra
        }
    }
}

// The ones that matter most. A key meant for the window must never agree to daily checks, however prominent the button
// for it is: Return ends what is typed in the sidebar's filter, and with nothing focused it goes looking for a button.
// And Escape, which people expect to mean Cancel, may be meant for that field, so it must leave a running check alone.
@Test(
    "Return and Escape answer nothing in the main window, and stop no check, with the focus nowhere or in a text field",
    .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)),
    arguments: [UpdateStripCase.updateQuestion, .updateChecking], [false, true])
func noKeyReachesTheStrip(strip: UpdateStripCase, typing: Bool) async throws {
    let defaults = InMemoryDefaults()
    let client = StrictClient(try strip.script)
    client.suspend()
    let clock = TestClock()
    let updates = try askingModel(client, defaults: defaults, clock: clock)
    let check = strip == .updateChecking ? try await SlowCheck.start(updates, clock) : nil
    let notice = updates.notice
    let size = CGSize(width: 1000, height: 660)
    func focus(_ host: NSView) throws {
        if typing {
            let field = try #require(typeText("orders", into: AXID.Sidebar.filter, in: host))
            try #require(host.window?.firstResponder === field)
        } else {
            host.window?.makeFirstResponder(nil)
            try #require(host.window?.firstResponder === host.window)
        }
    }
    let host = await hostView(WindowWithStrip(updates: updates) {}, size: size)
    for key in AnsweringKey.all {
        // In this very window, with the focus in the same place, the key does press a button that has it.
        var pressed = 0
        let control = await hostView(
            WindowWithStrip(updates: updates) { Button("Go") { pressed += 1 }.keyboardShortcut(key.shortcut) },
            size: size)
        try focus(control)
        try press(key, in: control)
        await settle(control)
        try #require(pressed == 1)

        try focus(host)
        try press(key, in: host)
        await settle(host)
        await letOthersRun()
        #expect(updates.notice == notice)
        #expect(defaults.savedKeys == ["updates.hasLaunched"])  // no answer
        #expect(check?.isOver != true && updates.isChecking == (check != nil))
        #expect(Set(strip.texts).isSubset(of: texts(in: host)))
    }

    // Nor is there a button AppKit would press for Return, in the window or in the strip alone.
    let appKit = await hostView(WindowWithStrip(updates: updates) { AppKitDefaultButton() }, size: size)
    try #require(appKit.window?.defaultButtonCell != nil)
    for place in [host, await hostStrip(updates)] {
        let window = try #require(place.window)
        #expect(window.defaultButtonCell == nil)
    }
}

// MARK: - What the server may say (AC10)

/// A server whose file says `json`, read as the app reads it.
private nonisolated struct PublishedFile: LatestReleaseClient {
    let json: String
    func latest() async throws(UpdateCheckError) -> LatestRelease { try LatestRelease(json: Data(json.utf8)) }
}

@Test(
    "the strip shows the numbers it could read and nothing else of the server's answer", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)),
    arguments: [
        (#"{"version": "1.4.0", "notes": "<b>Free gift</b>", "url": "https://example.com/"}"#, .updateAvailable),
        (#"{"version": "2.0.0", "minimumMacOS": "28.0", "message": "Call us"}"#, .updateNeedsSystem),
        // Read in part, these would say 1.4.0, or 1.4.0 and 28.0.
        (#"{"version": "1.4.0 <b>"}"#, .updateFailed),
        (#"{"version": "١.٤.٠"}"#, .updateFailed),
        (#"{"version": "1.4.0", "minimumMacOS": "٢٨.٠"}"#, .updateFailed),
        ("1.4.0", .updateFailed),
    ] as [(String, UpdateStripCase)])
func onlyParsedNumbersShow(json: String, strip: UpdateStripCase) async throws {
    let updates = try updatesModel(PublishedFile(json: json))
    await updates.checkNow()
    let host = await hostStrip(updates)
    #expect(texts(in: host) == strip.texts)
    #expect(hostedElement(AXID.Updates.banner, in: host)?.label == strip.texts[0])
}

/// Makes Egypt this process's region, where numbers are written with the digits ٠–٩.
private nonisolated func moveToEgypt() throws {
    passLaunchArguments(["AppleLocale": "ar_EG"])
    try #require(Locale.current.identifier == "ar_EG")
}

private func expectTheSameDigits(in strip: UpdateStripCase) async throws {
    // Here a number does change its digits, in a text made as the strip makes its own.
    let minimum = 28
    let number = await hostView(
        Text(String(localized: "tests.minimum", defaultValue: "macOS \(minimum)")), size: CGSize(width: 200, height: 40)
    )
    try #require(texts(in: number) == ["macOS ٢٨"])

    let host = await hostStrip(try await strip.shown())
    try #require(texts(in: host) == strip.texts)
    try #require(hostedElement(AXID.Updates.banner, in: host)?.label == strip.texts[0])
}

// The strip's texts are formatted for the Mac's region (`Locale.current`), and no view can be given another one. So
// each strip is hosted in a process of its own; what fails there fails this test.
@Test(
    "version numbers show in digits 0–9 under an Arabic locale", .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)),
    arguments: [UpdateStripCase.updateAvailable, .updateNewest, .updateNeedsSystem])
func versionsKeepTheirDigits(strip: UpdateStripCase) async {
    await #expect(processExitsWith: .success) { [name = strip.rawValue as String] in
        try moveToEgypt()
        try await expectTheSameDigits(in: try #require(UpdateStripCase(rawValue: name)))
    }
}

// MARK: - In the main window

/// Takes what's saved and forgets it, so that turning agents on leaves no preference file on the Mac.
private nonisolated final class ForgetfulDefaults: UserDefaults {
    override func set(_ value: Any?, forKey defaultName: String) {}
    override func object(forKey defaultName: String) -> Any? { nil }
}

/// Agents that are on, with one client paused after six refused requests, as the app pauses one (MCP-24).
func agentsWithPausedClient(_ workspace: WorkspaceModel) async throws -> AgentsHost {
    let agents = AgentsHost(
        workspace: workspace,
        auditStore: AuditStore(database: try AppDatabase.inMemory(migrations: AuditStore.migrations)),
        keychain: InMemoryKeychainClient(),
        defaults: try #require(ForgetfulDefaults(suiteName: "bison.tests.updates.\(UUID().uuidString)")),
        presenter: DenyAllPresenter(), clock: TestClock(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
    agents.preferences.isEnabled = true
    await agents.apply()
    var request = URLRequest(url: try #require(agents.serverURL))
    // A full parallel run can queue the call behind a minute of main-actor tests.
    request.timeoutInterval = 600
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("Bearer \(agents.token)", forHTTPHeaderField: "Authorization")
    request.httpBody = Data(
        """
        {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
          "name": "find", "arguments": {"connection": "nope", "database": "d", "collection": "c"},
          "_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": {},
                    "io.modelcontextprotocol/clientInfo": {"name": "Test Agent", "version": "1"}}}}
        """.utf8)
    for _ in 0..<6 { _ = try await URLSession.shared.data(for: request) }
    try await waitUntil { agents.pausedClient != nil }
    return agents
}

@Test(
    "the strip is at the top of the detail column, under the paused-agent strip", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func stripInTheMainWindow() async throws {
    let workspace = WorkspaceModel(connector: InMemoryDatabaseConnector())
    let agents = try await agentsWithPausedClient(workspace)
    let updates = try updatesModel(FakeLatestReleaseClient([try published("1.3.0")]))
    let size = CGSize(width: 1000, height: 620)
    let host = await hostView(MainWindow(model: workspace, agents: agents, updates: updates), size: size)
    #expect(hostedElement(AXID.Updates.banner, in: host) == nil)
    let paused = try #require(hostedElement(AXID.Agents.resumePaused, in: host))
    let screen = try #require(hostedElement(AXID.Main.newConnectionButton, in: host))

    await updates.checkNow()
    await settle(host)
    // The paused-agent strip keeps its place, and the new one follows right under it, at the top.
    let strip = try #require(hostedElement(AXID.Updates.banner, in: host))
    #expect(hostedElement(AXID.Agents.resumePaused, in: host)?.frame == paused.frame)
    #expect(strip.frame.minY >= paused.frame.maxY)
    #expect(strip.frame.minY < paused.frame.maxY + 20)
    // Its text starts right of the sidebar, and its button ends inside the window.
    let title = try #require(
        hostedElements(in: host).first {
            $0.text == UpdateStripCase.updateNewest.texts[0] && $0.role == NSAccessibility.Role.staticText.rawValue
        })
    let dismiss = try #require(hostedElement(AXID.Updates.dismiss, in: host))
    #expect(title.frame.minX > MainWindowLayout.sidebarMinWidth)
    #expect(dismiss.frame.minX > title.frame.maxX && dismiss.frame.maxX < size.width)
    // The screen below gives way instead of being covered.
    let moved = try #require(hostedElement(AXID.Main.newConnectionButton, in: host))
    #expect(moved.frame.minY > screen.frame.minY && moved.frame.minY > strip.frame.maxY)

    agents.preferences.isEnabled = false
    await agents.apply()
}

@Test(
    "every strip shows at the top of the main window and leaves the rest of it in view",
    .spec("UPD-01", "UPD-02", "UI-01"), .timeLimit(.minutes(3)), arguments: UpdateStripCase.allCases,
    [CGSize(width: 940, height: 600), CGSize(width: 1200, height: 760)])  // the smallest window, and a new one
func stripKeepsTheWindowInPlace(strip: UpdateStripCase, size: CGSize) async throws {
    let updates = try await strip.shown()
    let host = await hostView(
        MainWindow(model: WorkspaceModel(connector: InMemoryDatabaseConnector()), updates: updates), size: size)
    let banner = try #require(hostedElement(AXID.Updates.banner, in: host))
    #expect(banner.frame.minY >= 0 && banner.frame.maxY < 100)
    let filter = try #require(hostedElement(AXID.Sidebar.filter, in: host))
    #expect(filter.frame.minY > banner.frame.minY && filter.frame.maxY <= size.height)

    // Its buttons are whole: inside the strip and the window, as large as where there's room for everything, and the
    // text ends before them.
    let roomy = await hostStrip(updates, width: 2_000)
    let text = hostedElements(in: host).filter { strip.texts.contains($0.text) && $0.role == "AXStaticText" }
    #expect(text.count == strip.texts.count)
    for name in strip.buttons.map({ $0[0] }) {
        let button = try #require(hostedElement(name, in: host)).frame
        let natural = try #require(hostedElement(name, in: roomy)).frame
        #expect(button.size == natural.size)
        #expect(button.minX >= MainWindowLayout.sidebarMinWidth && button.maxX <= size.width)
        #expect(button.minY >= 0 && button.maxY <= banner.frame.maxY)
        #expect(text.allSatisfy { $0.frame.maxX <= button.minX })
    }
}

/// Where a version is found from.
enum VersionFinder: CaseIterable { case menuCommand, dailyCheck }

// AC18. The strip shows in the window behind the sheet. That the keyboard's focus stays in the sheet too is for the UI
// tests.
@Test(
    "a version found while a document is being edited leaves the sheet and the edits as they are",
    .spec("UPD-01", "EDT-01"), .timeLimit(.minutes(3)), arguments: VersionFinder.allCases)
func openSheetKeepsItsEdits(finder: VersionFinder) async throws {
    // A name only this test uses tells its sheet apart from those of the tests running meanwhile.
    let orders = MongoNamespace(database: "qa_shop", collection: "orders_\(UUID().uuidString.prefix(8))")
    let stored: BSONDocument = ["_id": 1, "name": "Ann", "price": 15.0]
    let connector = ScriptedDatabaseConnector(documents: [orders: [stored]])
    let local = ConnectionProfile(name: "Local", uri: "mongodb://localhost:27017")
    let workspace = WorkspaceModel(connections: [local], connector: connector)
    await workspace.connect(local.id)
    workspace.selection = .collection(local.id, database: orders.database, name: orders.collection)
    let tab = try #require(workspace.activeTab)
    let documents = try #require(workspace.documents(for: tab))
    await documents.reload()

    // Daily checks are on, and the last answer is 23 hours old.
    let defaults = InMemoryDefaults()
    let date = MacDate()
    let clock = TestClock()
    defaults.set(true, forKey: "updates.hasLaunched")
    defaults.set(true, forKey: "updates.checksDaily")
    defaults.set(date.now.addingTimeInterval(-23 * 60 * 60), forKey: "updates.lastCheck")
    let client = StrictClient([try published("1.4.0")])
    let updates = try updatesModel(client, defaults: defaults, date: date, clock: clock)
    updates.start()
    try await waitWhile { clock.pendingSleepCount == 0 }

    let before = openWindows()
    let host = await hostView(MainWindow(model: workspace, updates: updates), size: MainWindowLayout.defaultSize)
    documents.edit(row: 0)
    let editor = try #require(documents.editor)
    await settle(host)
    func openSheet() -> NSView? {
        presented(containing: AXID.Editor.sheet, showing: orders.description, since: before)
    }
    let sheet = try #require(openSheet())
    // One change is made, and another is half typed: "2" of a price of 20, which the document doesn't have yet. It's
    // typed through the model, because a field loses the focus, and its text is applied, when a test running meanwhile
    // opens a sheet of its own.
    func field(_ key: String) throws -> EditableDocument.NodeID {
        try #require(editor.document.children(of: nil).first { editor.document[$0]?.key == key })
    }
    let (name, price) = (try field("name"), try field("price"))
    editor.setPendingText("Annie", for: name)
    editor.commitText(for: name)
    editor.setPendingText("2", for: price)
    await settle(sheet)
    func textFields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields)
    }
    func priceField() -> NSTextField? { textFields(sheet).first { $0.isEditable && $0.stringValue == "2" } }
    let typing = try #require(priceField())
    let edited: BSONDocument = ["_id": 1, "name": "Annie", "price": 15.0]
    try #require(editor.document.document == edited && editor.document[price]?.pendingText == "2")
    #expect(hostedElement(AXID.Updates.banner, in: host) == nil)

    switch finder {
    case .menuCommand: await updates.checkNow()
    case .dailyCheck:
        date.now += 60 * 60
        clock.advance(by: .seconds(60 * 60))
        try await waitUntil { updates.notice != nil }
    }
    await settle(host)
    await settle(sheet)
    #expect(hostedElement(AXID.Updates.banner, in: host)?.label == "Tallhorn 1.4.0 is available")
    #expect(client.callCount == 1)

    // The same sheet, not a new one with the same document, and the same editor with both changes in it.
    #expect(openSheet() === sheet)
    #expect(documents.editor === editor)
    #expect(editor.document.document == edited && editor.hasUnsavedChanges)
    #expect(editor.document[price]?.pendingText == "2" && priceField() === typing)
    // Nothing was saved, and nothing asks whether to.
    #expect(connector.documents(in: orders) == [stored] && connector.calls.writes.isEmpty)
    #expect(!editor.didSave && editor.gate.pending == nil && editor.gate.problem == nil)

    // The person finishes typing, and both changes are there to save.
    editor.setPendingText("20", for: price)
    editor.commitText(for: price)
    #expect(editor.document.document == ["_id": 1, "name": "Annie", "price": 20.0])
    documents.editor = nil
    await settle(host)
}

/// A window nobody has opened, or that was closed. It notes whatever would show it, raise it or make it key, and does
/// none of it.
private final class ClosedWindow: NSWindow {
    private(set) var calls: [String] = []

    override func makeKeyAndOrderFront(_ sender: Any?) { calls.append(#function) }
    override func orderFront(_ sender: Any?) { calls.append(#function) }
    override func orderFrontRegardless() { calls.append(#function) }
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) { calls.append(#function) }
    override func makeKey() { calls.append(#function) }
    override func makeMain() { calls.append(#function) }
}

// AC8. An agent's or a person's work in another app must go on undisturbed.
@Test(
    "an automatic result never opens or activates a window, and only a version to download gets a strip",
    .spec("UPD-01"), .timeLimit(.minutes(3)), arguments: UpdateStripCase.answers)
func automaticResultOpensNothing(strip: UpdateStripCase) async throws {
    let defaults = InMemoryDefaults()
    defaults.set(true, forKey: "updates.hasLaunched")
    defaults.set(true, forKey: "updates.checksDaily")
    let client = FakeLatestReleaseClient(try strip.script)
    client.suspend()
    let clock = TestClock()
    let updates = try updatesModel(client, defaults: defaults, clock: clock)
    let size = CGSize(width: 1000, height: 620)
    let host = await hostView(
        MainWindow(model: WorkspaceModel(connector: InMemoryDatabaseConnector()), updates: updates), size: size)
    let window = ClosedWindow(
        contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered,
        defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    await settle(host)
    let wasActive = NSApplication.shared.isActive

    updates.start()
    try await waitWhile { client.callCount < 1 }
    client.resume()
    // The model sleeps until the next check once it has dealt with this one's answer, or with its failure.
    try await waitWhile { clock.pendingSleepCount == 0 }
    await settle(host)
    #expect((hostedElement(AXID.Updates.banner, in: host) != nil) == (strip == .updateAvailable))
    #expect(window.calls == [])
    #expect(!window.isVisible && !window.isKeyWindow)
    #expect(NSApplication.shared.isActive == wasActive)
}

// MARK: - The command

@Test("a build without an address has only About Tallhorn there", .spec("UPD-03"), .timeLimit(.minutes(3)))
func noCommandWithoutUpdates() async throws {
    let menu = await contextMenu(with: AppInfoCommands(updates: nil) { Issue.record("a window was opened") })
    #expect(menu?.items.map(\.title) == ["About Tallhorn"])
}

@Test(
    "Check for Updates… comes right after About Tallhorn, brings up the main window and runs one check",
    .spec("UPD-01", "UPD-03"), .timeLimit(.minutes(3)))
func checkForUpdatesCommand() async throws {
    let client = FakeLatestReleaseClient([try published("1.4.0"), .failure(.unreachable)])
    let updates = try updatesModel(client)
    var requestsWhenShown: [Int] = []
    let menu = await contextMenu(
        with: AppInfoCommands(updates: updates) { requestsWhenShown.append(client.callCount) })
    // No separator between them either. Opening the menu asks nothing.
    #expect(menu?.items.map(\.title) == ["About Tallhorn", "Check for Updates…"])
    #expect(requestsWhenShown == [] && client.callCount == 0)

    choose("Check for Updates…", in: menu)
    try await waitUntil { updates.notice != nil }
    await letOthersRun()
    #expect(requestsWhenShown == [0])  // once, and before the request, so the answer has a window to show in
    #expect(client.callCount == 1)
    let newer = try #require(AppVersion("1.4.0"))
    #expect(updates.notice == .available(newer))
}

@Test("Check for Updates… is disabled while its check runs", .spec("UPD-01"), .timeLimit(.minutes(3)))
func commandWhileChecking() async throws {
    let client = FakeLatestReleaseClient([try published("1.3.0")])
    client.suspend()
    let updates = try updatesModel(client)
    func menu() async -> NSMenu? { await contextMenu(with: AppInfoCommands(updates: updates) {}) }
    func enabled(_ menu: NSMenu?) -> [Bool]? { menu?.items.map(\.isEnabled) }

    let before = await menu()
    #expect(enabled(before) == [true, true])
    choose("Check for Updates…", in: before)
    try await waitWhile { client.callCount < 1 }
    #expect(enabled(await menu()) == [true, false])  // About Tallhorn stays
    client.resume()
    try await waitUntil { updates.notice != nil }
    #expect(enabled(await menu()) == [true, true])
}
