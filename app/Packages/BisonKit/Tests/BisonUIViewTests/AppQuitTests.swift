import AppKit
import BisonTestSupport
import SuiteTestSupport
import Testing

@testable import BisonUI

// QA F-M7-5: ⌘Q did nothing while a sheet was open, and unsaved work was never mentioned.
@MainActor
@Test("Quit asks before discarding unsaved work: Discard and Quit is destructive and never the default")
func quitQuestion() {
    let alert = AppQuit.makeAlert()
    #expect(alert.messageText == "Quit Tallhorn and discard your changes?")
    #expect(alert.buttons.map(\.title) == ["Discard and Quit", "Cancel"])
    #expect(alert.buttons[0].hasDestructiveAction && alert.buttons[0].keyEquivalent.isEmpty)
    #expect(alert.buttons[1].keyEquivalent == "\u{1b}")  // Escape cancels
}

@MainActor
@Test("quitting ends every sheet first, the innermost first")
func quitEndsSheets() async throws {
    let windows = [400, 300, 200].map { width in
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: width / 2), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false  // ARC owns it
        return window
    }
    let (window, sheet, inner) = (windows[0], windows[1], windows[2])
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    var ended: [String] = []
    window.beginSheet(sheet) { _ in ended.append("sheet") }
    sheet.beginSheet(inner) { _ in ended.append("inner") }
    try await waitWhile { window.attachedSheet == nil || sheet.attachedSheet == nil }
    AppQuit.endSheets(on: window)
    try await waitWhile { ended.count < 2 }
    #expect(ended == ["inner", "sheet"])
    #expect(window.attachedSheet == nil && sheet.attachedSheet == nil)
}

@MainActor
private func testWindow(width: CGFloat) -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: width / 2), styleMask: [.titled], backing: .buffered,
        defer: false)
    window.isReleasedWhenClosed = false  // ARC owns it
    return window
}

@MainActor
@Test("with unsaved work, Quit asks on the topmost sheet; Cancel keeps everything, Discard and Quit ends it all")
func quitAsksOnTheTopmostSheet() async throws {
    let window = testWindow(width: 500)
    let sheet = testWindow(width: 400)
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    window.beginSheet(sheet) { _ in }
    try await waitWhile { window.attachedSheet == nil }
    var terminated = 0

    AppQuit.quit(askFirst: true, from: window, windows: { [window] }, terminate: { terminated += 1 })
    try await waitWhile { sheet.attachedSheet == nil }
    var question = try #require(sheet.attachedSheet)
    sheet.endSheet(question, returnCode: .alertSecondButtonReturn)  // Cancel
    try await waitWhile { sheet.attachedSheet != nil }
    #expect(terminated == 0 && window.attachedSheet === sheet)

    AppQuit.quit(askFirst: true, from: window, windows: { [window] }, terminate: { terminated += 1 })
    try await waitWhile { sheet.attachedSheet == nil }
    question = try #require(sheet.attachedSheet)
    sheet.endSheet(question, returnCode: .alertFirstButtonReturn)  // Discard and Quit
    try await waitWhile { terminated == 0 }
    #expect(terminated == 1)
    try await waitWhile { window.attachedSheet != nil }
}

@MainActor
@Test("without unsaved work, or without a window, Quit ends the sheets and quits at once")
func quitWithoutAsking() async throws {
    let window = testWindow(width: 500)
    let sheet = testWindow(width: 400)
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    window.beginSheet(sheet) { _ in }
    try await waitWhile { window.attachedSheet == nil }
    var terminated = 0
    AppQuit.quit(askFirst: false, from: window, windows: { [window, sheet] }, terminate: { terminated += 1 })
    #expect(terminated == 1)
    try await waitWhile { window.attachedSheet != nil }
    AppQuit.quit(askFirst: true, from: nil, windows: { [] }, terminate: { terminated += 1 })
    #expect(terminated == 2)
}

@MainActor
@Test("quitting from the Dock or at logout asks too when there's unsaved work, and answers AppKit later")
func otherQuitsAsk() async throws {
    let window = testWindow(width: 500)
    let sheet = testWindow(width: 400)
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    window.beginSheet(sheet) { _ in }
    try await waitWhile { window.attachedSheet == nil }
    #expect(AppQuit.questionWindow(in: NSApplication.shared) != nil)  // the editor's window, even when it isn't key
    var replies: [Bool] = []

    let later = AppQuit.shouldTerminate(
        hasUnsavedWork: true, from: window, windows: { [window] }, reply: { replies.append($0) })
    #expect(later == .terminateLater)
    try await waitWhile { sheet.attachedSheet == nil }
    sheet.endSheet(try #require(sheet.attachedSheet), returnCode: .alertSecondButtonReturn)  // Cancel
    try await waitWhile { replies.isEmpty }
    #expect(replies == [false] && window.attachedSheet === sheet)

    _ = AppQuit.shouldTerminate(
        hasUnsavedWork: true, from: window, windows: { [window] }, reply: { replies.append($0) })
    try await waitWhile { sheet.attachedSheet == nil }
    sheet.endSheet(try #require(sheet.attachedSheet), returnCode: .alertFirstButtonReturn)  // Discard and Quit
    try await waitWhile { replies.count < 2 }
    #expect(replies == [false, true])
    try await waitWhile { window.attachedSheet != nil }

    // Nothing unsaved: at once, sheets ended.
    window.beginSheet(sheet) { _ in }
    try await waitWhile { window.attachedSheet == nil }
    let now = AppQuit.shouldTerminate(
        hasUnsavedWork: false, from: window, windows: { [window] }, reply: { replies.append($0) })
    #expect(now == .terminateNow && replies.count == 2)
    try await waitWhile { window.attachedSheet != nil }
}

/// Stands in for NSApplication: records how the quit ended instead of ending the test run.
@MainActor
private final class FakeApplication: QuitTarget {
    var keyWindow: NSWindow?
    var mainWindow: NSWindow?
    var windows: [NSWindow] = []
    var terminated = 0
    var replies: [Bool] = []
    func terminate(_ sender: Any?) { terminated += 1 }
    func reply(toApplicationShouldTerminate shouldTerminate: Bool) { replies.append(shouldTerminate) }
}

@MainActor
@Test("the menu's Quit is remembered, so the termination it starts doesn't ask again; other quits ask")
func quitThroughTheApplication() async throws {
    let application = FakeApplication()
    let window = testWindow(width: 500)
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    application.mainWindow = window
    application.windows = [window]
    let saved = (AppQuit.hasUnsavedWork, AppQuit.isConfirmed, AppQuit.discardEditors)
    defer { (AppQuit.hasUnsavedWork, AppQuit.isConfirmed, AppQuit.discardEditors) = saved }
    var discarded = 0
    AppQuit.discardEditors = { discarded += 1 }

    // Nothing unsaved: quits at once.
    AppQuit.hasUnsavedWork = { false }
    AppQuit.isConfirmed = false
    #expect(AppQuit.shouldTerminate(application) == .terminateNow)

    // Unsaved: the Dock's quit asks, and AppKit hears the answer later.
    AppQuit.hasUnsavedWork = { true }
    #expect(AppQuit.shouldTerminate(application) == .terminateLater)
    try await waitWhile { window.attachedSheet == nil }
    window.endSheet(try #require(window.attachedSheet), returnCode: .alertFirstButtonReturn)
    try await waitWhile { application.replies.isEmpty }
    #expect(application.replies == [true] && AppQuit.isConfirmed && discarded == 1)
    #expect(AppQuit.shouldTerminate(application) == .terminateNow)  // already confirmed

    // The menu's own Quit without asking terminates, and is confirmed.
    // The editors close through their models first, and the app terminates a turn later (SwiftUI cancels a
    // termination while one of its sheets is still presented).
    AppQuit.isConfirmed = false
    AppQuit.quit(askFirst: false, application: application)
    #expect(AppQuit.isConfirmed && discarded == 2 && application.terminated == 0)
    try await waitWhile { application.terminated == 0 }
    #expect(application.terminated == 1)
}
