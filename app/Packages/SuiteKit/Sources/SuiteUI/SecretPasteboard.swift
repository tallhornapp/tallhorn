import AppKit

/// Copies text that must not linger: tokens, snippets containing credentials. Marks it with the nspasteboard.org
/// concealed and transient types, which clipboard managers and history tools honour by not recording it.
public enum SecretPasteboard {
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    public static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, concealedType, transientType], owner: nil)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: concealedType)
        pasteboard.setString("", forType: transientType)
    }
}
