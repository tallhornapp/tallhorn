import AppKit
import BisonAXID
import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import BisonUI

/// A fresh preferences store, so a pane never reads or writes the test process's own defaults.
private func preferences() throws -> UserDefaults {
    try #require(UserDefaults(suiteName: "bison-settings-\(UUID().uuidString)"))
}

@MainActor
@Test("the data font size reads its size to VoiceOver, not the stepper's count", .timeLimit(.minutes(3)))
func dataFontSizeValue() async throws {
    let store = try preferences()
    store.set(14.0, forKey: PreferenceKey.dataFontSize)
    let host = await hostView(
        GeneralSettingsPane().defaultAppStorage(store), size: CGSize(width: 520, height: 420))
    let stepper = try #require(hostedElement(AXID.Settings.dataFontSize, in: host))
    #expect(stepper.label == "Data font size")
    #expect(stepper.value == "14 pt")
}

@MainActor
@Test("General shows the saved default view and autocomplete choice", .spec("DOC-09"), .timeLimit(.minutes(3)))
func generalPreferences() async throws {
    let store = try preferences()
    var host = await hostView(GeneralSettingsPane().defaultAppStorage(store), size: CGSize(width: 520, height: 420))
    #expect(hostedElement(AXID.Settings.defaultView, in: host)?.value == "Table")
    #expect(hostedElement(AXID.Settings.autocomplete, in: host)?.value == "1")  // on unless turned off
    #expect(shows("Suggest field names and operators while typing", in: host))
    store.set(DocumentsViewMode.tree.rawValue, forKey: PreferenceKey.defaultView)
    store.set(false, forKey: PreferenceKey.autocomplete)
    host = await hostView(GeneralSettingsPane().defaultAppStorage(store), size: CGSize(width: 520, height: 420))
    #expect(hostedElement(AXID.Settings.defaultView, in: host)?.value == "Tree")
    #expect(hostedElement(AXID.Settings.autocomplete, in: host)?.value == "0")
}

// AC13's Settings half, in the window's own content.
@MainActor
@Test("General has an Updates section only with an updates model", .spec("UPD-03"), .timeLimit(.minutes(3)))
func updatesSection() async throws {
    func settings(_ updates: UpdatesModel?) async throws -> NSView {
        await hostView(
            SettingsRoot(updates: updates).defaultAppStorage(try preferences()),
            size: CGSize(width: SettingsLayout.width, height: 600))
    }
    let title = "Check for new versions once a day"
    // The same two sentences as under the question, where the person can agree too.
    let explanation = UpdateStripCase.updateQuestion.texts[1]

    let without = try await settings(nil)
    #expect(shows("Suggest field names and operators while typing", in: without))  // General, to its last row
    #expect(hostedElement(AXID.Updates.settingsToggle, in: without) == nil)
    for text in ["Updates", title, explanation] { #expect(!shows(text, in: without)) }

    let defaults = InMemoryDefaults()
    let updates = try askingModel(defaults: defaults)
    let with = try await settings(updates)
    let toggle = try #require(hostedElement(AXID.Updates.settingsToggle, in: with))
    #expect(toggle.role == NSAccessibility.Role.checkBox.rawValue && toggle.label == title && toggle.isEnabled)
    let elements = hostedElements(in: with)
    #expect(elements.contains { $0.text == "Updates" && $0.role == "AXHeading" })
    #expect(elements.contains { $0.text == explanation && $0.role == NSAccessibility.Role.staticText.rawValue })
    // Opening Settings answers nothing, saves nothing and asks the server nothing (a request fails this test).
    await letOthersRun()
    #expect(updates.notice == .question && defaults.savedKeys == ["updates.hasLaunched"])
}

@MainActor
@Test(
    "the switch reads and sets daily checks: one request once it's on, none after it's off", .spec("UPD-02"),
    .timeLimit(.minutes(3)))
func dailyChecksSwitch() async throws {
    let client = StrictClient([try published("1.3.0")])
    let defaults = InMemoryDefaults()
    let date = MacDate()
    let clock = TestClock()
    let updates = try askingModel(client, defaults: defaults, date: date, clock: clock)
    let strip = await hostStrip(updates)
    let pane = await hostView(
        GeneralSettingsPane(updates: updates).defaultAppStorage(try preferences()),
        size: CGSize(width: 560, height: 490))
    func value() -> String? { hostedElement(AXID.Updates.settingsToggle, in: pane)?.value }
    func saved() -> Bool? { defaults.object(forKey: "updates.checksDaily") as? Bool }
    #expect(value() == "0" && saved() == nil)  // off while nobody has answered

    turnSwitch(AXID.Updates.settingsToggle, on: true, in: pane)
    try #require(updates.checksDaily && saved() == true)
    #expect(updates.notice == nil)  // the question is answered
    try await waitWhile { clock.pendingSleepCount == 0 }  // the check is done, and the next one waits for tomorrow
    await settle(pane)
    await settle(strip)
    #expect(client.callCount == 1)
    #expect(value() == "1")
    #expect(hostedElement(AXID.Updates.banner, in: strip) == nil)

    turnSwitch(AXID.Updates.settingsToggle, on: false, in: pane)
    #expect(!updates.checksDaily && saved() == false)
    await settle(pane)
    await settle(strip)
    #expect(value() == "0")
    #expect(hostedElement(AXID.Updates.banner, in: strip) == nil)  // and it stays answered
    // Two days later still nobody has asked the server again.
    date.now += 2 * 24 * 60 * 60
    clock.advance(by: .seconds(2 * 24 * 60 * 60))
    await letOthersRun()
    #expect(client.callCount == 1 && clock.pendingSleepCount == 0)
}

@MainActor
@Test(
    "Check Daily, pressed in the question, turns the switch on in Settings that are already open", .spec("UPD-02"),
    .timeLimit(.minutes(3)))
func dailyChecksSwitchFollowsTheQuestion() async throws {
    let updates = try askingModel(StrictClient([try published("1.3.0")]))
    let strip = await hostStrip(updates)
    func settings() async throws -> NSView {
        await hostView(
            GeneralSettingsPane(updates: updates).defaultAppStorage(try preferences()),
            size: CGSize(width: 560, height: 490))
    }
    func value(in pane: NSView) -> String? { hostedElement(AXID.Updates.settingsToggle, in: pane)?.value }
    let open = try await settings()
    press(AXID.Updates.checkDaily, in: strip)
    await settle(open)
    #expect(value(in: open) == "1")
    #expect(value(in: try await settings()) == "1")  // and in Settings opened later
    updates.checksDaily = false
    await settle(open)
    #expect(value(in: open) == "0")
}

@MainActor
@Test(
    "Privacy says what's collected and links to the system's crash-data setting, the policy and the terms",
    .spec("FREE-01"), .timeLimit(.minutes(3)))
func privacyPane() async throws {
    let host = await hostView(PrivacySettingsPane(), size: CGSize(width: 520, height: 360))
    // All of it: nothing about purchases (FREE-01).
    #expect(hostedElements(in: host).contains { $0.text == "Tallhorn collects no analytics or usage data." })
    #expect(hostedElement(AXID.Settings.analyticsSettings, in: host) != nil)
    #expect(PrivacySettingsPane.analyticsSettingsURL?.scheme == "x-apple.systempreferences")
    #expect(hostedElement(AXID.Legal.privacyPolicy, in: host) != nil)
    #expect(hostedElement(AXID.Legal.termsOfUse, in: host) != nil)
}
