import AppKit

/// Copy commands put plain text on the pasteboard through here (tests pass their own pasteboard).
enum Clipboard {
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
