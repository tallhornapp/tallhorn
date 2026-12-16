import AppKit
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteEditor

@MainActor
private func makeEditor(text: String = "") -> (PlainTextEditorView, NSWindow) {
    let view = PlainTextEditorView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 320), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView?.addSubview(view)
    view.textView.string = text
    view.layoutSubtreeIfNeeded()
    return (view, window)
}

@MainActor
@Test("nothing typed is replaced: quotes, dashes, text replacement, spelling and links are all off")
func noSubstitutions() {
    let (view, _) = makeEditor()
    let text = view.textView
    #expect(!text.isRichText && text.allowsUndo)
    #expect(!text.isAutomaticQuoteSubstitutionEnabled)
    #expect(!text.isAutomaticDashSubstitutionEnabled)
    #expect(!text.isAutomaticTextReplacementEnabled)
    #expect(!text.isAutomaticSpellingCorrectionEnabled)
    #expect(!text.isContinuousSpellCheckingEnabled)
    #expect(!text.isGrammarCheckingEnabled)
    #expect(!text.isAutomaticLinkDetectionEnabled)
    #expect(!text.isAutomaticDataDetectionEnabled)
    #expect(!text.isAutomaticTextCompletionEnabled)
    #expect(!text.smartInsertDeleteEnabled)
    #expect(text.enabledTextCheckingTypes == 0)
    #expect(text.usesFindBar)
}

@MainActor
@Test("typing reports the text exactly as typed")
func typingReportsText() {
    var reported: [String] = []
    let (view, window) = makeEditor(text: "{}")
    view.onTextChange = { reported.append($0) }
    window.makeFirstResponder(view.textView)
    view.textView.setSelectedRange(NSRange(location: 1, length: 0))
    view.textView.insertText(#""a--b": "it's""#, replacementRange: view.textView.selectedRange())
    #expect(view.textView.string == #"{"a--b": "it's"}"#)
    #expect(reported.last == #"{"a--b": "it's"}"#)
}

@MainActor
@Test("replacing the text from outside can be undone, and the same text changes nothing")
func programmaticReplacement() throws {
    var reported: [String] = []
    let (view, window) = makeEditor(text: "abc")
    view.onTextChange = { reported.append($0) }
    window.makeFirstResponder(view.textView)
    view.setText("abc")
    #expect(reported.isEmpty)
    view.setText("xyz")
    #expect(view.textView.string == "xyz" && reported == ["xyz"])
    let undo = try #require(view.textView.undoManager)
    #expect(undo.canUndo)
    undo.undo()
    #expect(view.textView.string == "abc")

    // Read-only text is replaced the same way, and stays read-only.
    view.configure(font: Typography.dataNSFont(), isEditable: false)
    view.setText("{ }")
    #expect(view.textView.string == "{ }" && !view.textView.isEditable)
}

@MainActor
@Test("font and editability apply only when they change")
func configuration() {
    let (view, _) = makeEditor(text: "x")
    let large = Typography.dataNSFont(DataFontSize(18))
    view.configure(font: large, isEditable: false)
    #expect(view.textView.font == large && !view.textView.isEditable && view.textView.isSelectable)
    view.configure(font: large, isEditable: true)
    #expect(view.textView.isEditable)
}

@MainActor
@Test("the text view fills the visible height, so a click below short text lands in it")
func fillsVisibleHeight() {
    let (view, _) = makeEditor(text: "short")
    #expect(view.textView.minSize.height == view.scrollView.contentSize.height)
    #expect(view.textView.frame.height >= view.scrollView.contentSize.height)
}

@MainActor
@Test("the SwiftUI editor shows its text, binds edits back, and labels the text view")
func swiftUIBridge() throws {
    var text = "{\n  \"a\": 1\n}"
    let binding = Binding(get: { text }, set: { text = $0 })
    let editor = PlainTextEditor(
        text: binding, accessibilityLabel: "Extended JSON", accessibilityIdentifier: "editor.raw")
    let host = snapshotHost(editor, size: CGSize(width: 300, height: 120), appearance: .light)
    let view = try #require(host.firstSubview(of: PlainTextEditorView.self))
    #expect(view.textView.string == text)
    #expect(view.textView.accessibilityLabel() == "Extended JSON")
    #expect(view.textView.accessibilityIdentifier() == "editor.raw")
    view.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
    #expect(text.hasPrefix("x{"))
}

@MainActor
@Test("text that only changes Unicode normalization still goes both ways")
func normalizationChanges() throws {
    let composed = "Caf\u{E9}"
    let decomposed = "Cafe\u{301}"
    var text = composed
    let binding = Binding(get: { text }, set: { text = $0 })
    let host = snapshotHost(
        PlainTextEditor(text: binding, accessibilityLabel: "Text"), size: CGSize(width: 300, height: 80),
        appearance: .light)
    let view = try #require(host.firstSubview(of: PlainTextEditorView.self))
    // Pasting the decomposed form over the composed one reaches the binding.
    let whole = NSRange(location: 0, length: (view.textView.string as NSString).length)
    view.textView.insertText(decomposed, replacementRange: whole)
    #expect(Array(text.utf8) == Array(decomposed.utf8))
    // And the composed form set from outside reaches the text view.
    view.setText(composed)
    #expect(Array(view.textView.string.utf8) == Array(composed.utf8))
}

extension NSView {
    fileprivate func firstSubview<T: NSView>(of type: T.Type) -> T? {
        for subview in subviews {
            if let match = subview as? T { return match }
            if let match = subview.firstSubview(of: type) { return match }
        }
        return nil
    }
}

@MainActor
@Test("typing undo lives in the editor, never on the window's stack, so ⌘Z can't reach a removed editor")
func editorOwnsUndoHistory() throws {
    // QA F-M12-1: typing left actions on the window's undo manager that targeted a text view SwiftUI had freed.
    let (view, window) = makeEditor(text: "{}")
    window.makeFirstResponder(view.textView)
    view.textView.setSelectedRange(NSRange(location: 1, length: 0))
    view.textView.insertText("a: 1", replacementRange: view.textView.selectedRange())
    view.textView.breakUndoCoalescing()
    #expect(view.textView.undoManager === view.textUndoManager)
    #expect(view.textUndoManager.canUndo)
    #expect(window.undoManager?.canUndo != true)
    view.textUndoManager.undo()
    #expect(view.textView.string == "{}")
    view.removeFromSuperview()
    #expect(window.undoManager?.canUndo != true)
}

@MainActor
@Test("ending an edit is reported, so text can apply when the user leaves the editor rather than per keystroke")
func endEditing() {
    let (view, window) = makeEditor(text: "a")
    var ended = 0
    view.onEndEditing = { ended += 1 }
    window.makeFirstResponder(view.textView)
    view.textView.insertText("\nb", replacementRange: NSRange(location: 1, length: 0))
    #expect(ended == 0 && view.textView.string == "a\nb")  // Return starts a line; nothing is committed
    window.makeFirstResponder(nil)
    #expect(ended == 1)
}
