import AppKit
import SwiftUI

/// Quit Bison (QA F-M7-5): AppKit's own Quit did nothing while a sheet was up, without a word. This one ends the
/// sheets and quits, and when an editor holds unsaved work it asks first, whichever way the quit came (the menu, the
/// Dock, the app switcher, logging out: `BisonAppDelegate`).
@MainActor
enum AppQuit {
    /// Whether an open editor holds unsaved work; the scenes set it.
    static var hasUnsavedWork: @MainActor () -> Bool = { false }
    /// Closes the editors through their models once quitting is decided; the scenes set it.
    static var discardEditors: @MainActor () -> Void = {}
    /// Set once the person chose to quit, so the termination that follows doesn't ask again.
    static var isConfirmed = false

    /// Bison ▸ Quit Bison.
    static func quit(askFirst: Bool, application: some QuitTarget = NSApplication.shared) {
        quit(
            askFirst: askFirst, from: questionWindow(in: application), windows: { application.windows },
            terminate: {
                isConfirmed = true
                discardEditors()
                // A turn later: SwiftUI takes its sheets down first, or it cancels the termination itself (without
                // asking the delegate) while one is still presented.
                DispatchQueue.main.async { application.terminate(nil) }
            })
    }

    /// The app delegate's answer to any quit, the menu's own included (then already confirmed).
    static func shouldTerminate(_ application: some QuitTarget) -> NSApplication.TerminateReply {
        if isConfirmed { return .terminateNow }
        return shouldTerminate(
            hasUnsavedWork: hasUnsavedWork(), from: questionWindow(in: application), windows: { application.windows },
            reply: { quits in
                isConfirmed = quits
                if quits { discardEditors() }
                application.reply(toApplicationShouldTerminate: quits)
            })
    }

    /// A quit Bison didn't start: at once (its sheets ended) without unsaved work, or after the question, answered
    /// through `reply`.
    static func shouldTerminate(
        hasUnsavedWork: Bool, from window: NSWindow?, windows: @escaping @MainActor () -> [NSWindow],
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        guard hasUnsavedWork, let window else {
            endSheets(of: windows()) {}
            return .terminateNow
        }
        ask(on: window, windows: windows, terminate: { reply(true) }, cancel: { reply(false) })
        return .terminateLater
    }

    /// Asks on the topmost sheet of `window` when `askFirst` (and there's a window to ask on), then ends the sheets of
    /// `windows` and calls `terminate`; Cancel leaves everything as it was.
    static func quit(
        askFirst: Bool, from window: NSWindow?, windows: @escaping @MainActor () -> [NSWindow],
        terminate: @escaping @MainActor () -> Void
    ) {
        guard askFirst, let window else {
            endSheets(of: windows(), andThen: terminate)
            return
        }
        ask(on: window, windows: windows, terminate: terminate, cancel: {})
    }

    private static func ask(
        on window: NSWindow, windows: @escaping @MainActor () -> [NSWindow], terminate: @escaping @MainActor () -> Void,
        cancel: @escaping @MainActor () -> Void
    ) {
        // A minimized window shows its question once it's back.
        if window.isMiniaturized { window.deminiaturize(nil) }
        // On the topmost sheet: on a window that already has one, the question would wait until that one closed.
        var host = window
        while let sheet = host.attachedSheet { host = sheet }
        let alert = makeAlert()
        alert.beginSheetModal(for: host) { response in
            guard response == .alertFirstButtonReturn else { return cancel() }
            endSheets(of: windows(), andThen: terminate)
        }
    }

    /// Where to ask: the key or main window, or else the window holding the editor's sheet (a minimized main window is
    /// neither key nor main).
    static func questionWindow(in application: some QuitTarget) -> NSWindow? {
        application.keyWindow ?? application.mainWindow
            ?? application.windows.first { $0.sheetParent == nil && $0.attachedSheet != nil }
    }

    /// "Discard and Quit" (destructive, so never the default: Return does nothing) and Cancel (Escape, which NSAlert
    /// gives a button titled Cancel; making Cancel the Return default would take Escape away from it).
    static func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "appQuit.quitAndDiscard", defaultValue: "Quit Tallhorn and discard your changes?")
        alert.informativeText = String(
            localized: "appQuit.anEditorHasChanges", defaultValue: "An open editor has changes that weren't saved.")
        let discard = alert.addButton(
            withTitle: String(localized: "appQuit.discardAndQuit", defaultValue: "Discard and Quit"))
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        // Set here: NSAlert gives Escape only to a button titled "Cancel", and the title is localized.
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    static func endSheets(of windows: [NSWindow], andThen terminate: @MainActor () -> Void) {
        for window in windows where window.sheetParent == nil { endSheets(on: window) }
        terminate()
    }

    /// The innermost sheet first: a sheet ends after the one on top of it.
    static func endSheets(on window: NSWindow) {
        guard let sheet = window.attachedSheet else { return }
        endSheets(on: sheet)
        window.endSheet(sheet)
    }
}

/// What quitting needs of the application: its windows, and ending (tests stand in for it).
@MainActor
protocol QuitTarget: AnyObject {
    var keyWindow: NSWindow? { get }
    var mainWindow: NSWindow? { get }
    var windows: [NSWindow] { get }
    func terminate(_ sender: Any?)
    func reply(toApplicationShouldTerminate shouldTerminate: Bool)
}

extension NSApplication: QuitTarget {}

/// Routes every quit through `AppQuit`, so unsaved work is asked about however Bison is quit.
public final class BisonAppDelegate: NSObject, NSApplicationDelegate {
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppQuit.shouldTerminate(sender)
    }
}
