import AppKit
import SnapshotTesting
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteEditor

@MainActor
private func makeField(
    text: String = "", completions: ((String, Int) -> [CompletionSuggestion])? = nil,
    onSubmit: @escaping () -> Void = {}
) -> (CodeFieldView, NSWindow) {
    let view = CodeFieldView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView?.addSubview(view)
    view.configuration = CodeFieldView.Configuration(
        placeholder: "{ }",
        highlight: { text in
            text.isEmpty
                ? []
                : [
                    SyntaxToken(range: 0..<1, role: .punctuation),
                    SyntaxToken(range: 0..<text.utf16.count + 5, role: .string),
                ]
        }, completions: completions, onSubmit: onSubmit)
    view.setText(text)
    return (view, window)
}

@MainActor
@Test("tokens colour the text; out-of-range tokens are ignored")
func highlighting() throws {
    let (view, _) = makeField(text: "{a}")
    let storage = try #require(view.textView.textStorage)
    let brace = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    #expect(brace == .secondaryLabelColor)
    let body = storage.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor
    #expect(body == .labelColor)  // the too-long string token was skipped
    for role in [
        SyntaxRole.key, .string, .number, .keyword, .function, .regex, .comment, .operatorKey, .punctuation, .plain,
        .invalid,
    ] {
        _ = CodeFieldView.color(for: role)
    }
    #expect(CodeFieldView.color(for: .invalid) == .systemRed)
    #expect(CodeFieldView.color(for: .number) == ValueTypePalette.nsColor(for: .number))
}

@MainActor
@Test("errors are underlined with a tooltip, including errors at the end of the text")
func errorUnderline() throws {
    let (view, _) = makeField(text: "{a: }")
    view.configuration.error = CodeFieldView.ErrorMark(range: 4..<5, message: "Expected a value")
    let storage = try #require(view.textView.textStorage)
    #expect(storage.attribute(.underlineStyle, at: 4, effectiveRange: nil) != nil)
    #expect(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil)
    #expect(view.textView.toolTip == "Expected a value")
    view.configuration.error = CodeFieldView.ErrorMark(range: 5..<5, message: "Unexpected end")
    #expect(storage.attribute(.underlineStyle, at: 4, effectiveRange: nil) != nil)
    view.configuration.error = nil
    #expect(view.textView.toolTip == nil)
}

@MainActor
@Test("height grows with lines up to the maximum")
func height() {
    let (view, _) = makeField(text: "a")
    let one = view.fittingHeight
    view.setText("a\nb\nc")
    #expect(view.fittingHeight > one)
    view.setText("1\n2\n3\n4\n5\n6\n7")
    let capped = view.fittingHeight
    view.setText("1\n2\n3\n4\n5\n6\n7\n8\n9")
    #expect(view.fittingHeight == capped)
    #expect(view.intrinsicContentSize.height == capped)
    #expect(view.textView.lineCount(upTo: 100) == 9)
    #expect(view.textView.lineCount(upTo: 4) == 4)
    view.setText("a\n")
    #expect(view.textView.lineCount(upTo: 100) == 2)  // the empty line after the last break counts
}

@Test("a filling field takes the offered height, never less than one line, and scrolls text taller than that")
func fillingHeight() {
    #expect(CodeField.height(proposed: 500, fitting: 40, oneLine: 22, fillsHeight: true) == 500)
    // A script taller than its pane stays in the pane and scrolls.
    #expect(CodeField.height(proposed: 300, fitting: 620, oneLine: 22, fillsHeight: true) == 300)
    #expect(CodeField.height(proposed: 10, fitting: 40, oneLine: 22, fillsHeight: true) == 22)
    #expect(CodeField.height(proposed: nil, fitting: 40, oneLine: 22, fillsHeight: true) == 40)
    #expect(CodeField.height(proposed: .infinity, fitting: 40, oneLine: 22, fillsHeight: true) == 40)
    #expect(CodeField.height(proposed: 500, fitting: 40, oneLine: 22, fillsHeight: false) == 40)
}

@MainActor
@Test("one line's height doesn't depend on the text")
func oneLineHeight() {
    let (view, _) = makeField()
    let empty = view.oneLineHeight
    #expect(view.fittingHeight == empty)
    view.setText("1\n2\n3")
    #expect(view.oneLineHeight == empty)
    #expect(view.fittingHeight > empty)
}

@MainActor
@Test("a filling field has no height of its own, which would hold its scroll view taller than the field")
func fillingFieldHasNoIntrinsicHeight() {
    let (view, _) = makeField()
    view.setText("1\n2\n3")
    #expect(view.intrinsicContentSize.height == view.fittingHeight)
    view.configuration.fillsHeight = true
    #expect(view.intrinsicContentSize.height == NSView.noIntrinsicMetric)
}

@MainActor
@Test("new text starts at its top")
func newTextStartsAtItsTop() {
    let (view, _) = makeField()
    view.setText((0..<50).map(String.init).joined(separator: "\n"))
    view.layoutSubtreeIfNeeded()
    view.textView.scrollToEndOfDocument(nil)
    #expect(view.scrollView.contentView.bounds.minY > 0)
    view.setText((100..<150).map(String.init).joined(separator: "\n"))
    #expect(view.scrollView.contentView.bounds.minY == 0)
}

@MainActor
@Test("typing reports the new text; Return submits; ⌥-Return is left to the text view")
func typingAndSubmit() {
    var submitted = 0
    var reported = ""
    let (view, _) = makeField(onSubmit: { submitted += 1 })
    view.onTextChange = { reported = $0 }
    view.textView.string = "{x: 1}"
    view.textDidChange(Notification(name: NSText.didChangeNotification))
    #expect(reported == "{x: 1}")
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(submitted == 1)
    #expect(!view.textView(view.textView, doCommandBy: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))))
    #expect(!view.textView(view.textView, doCommandBy: #selector(NSResponder.moveLeft(_:))))
    view.setText("{x: 1}")  // same text: no reset
    #expect(view.textView.string == "{x: 1}")
}

@MainActor
@Test("completions show while typing a word, move, accept and dismiss")
func completions() {
    let suggestions = [
        CompletionSuggestion(label: "status", insertText: "status", detail: "string 100%", replacementRange: 1..<3),
        CompletionSuggestion(label: "stock", insertText: "stock", symbolName: "number", replacementRange: 1..<3),
    ]
    let (view, window) = makeField(text: "{st", completions: { _, _ in suggestions })
    window.makeFirstResponder(view.textView)
    view.textView.setSelectedRange(NSRange(location: 3, length: 0))
    view.updateCompletions()
    #expect(view.popup.isVisible)
    #expect(view.popup.selected?.label == "status")
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.moveDown(_:))))
    #expect(view.popup.selected?.label == "stock")
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.moveUp(_:))))
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.insertTab(_:))))
    #expect(view.textView.string == "{status")
    #expect(!view.popup.isVisible)

    view.textView.setSelectedRange(NSRange(location: 7, length: 0))
    view.updateCompletions(force: true)
    #expect(view.popup.isVisible)
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(!view.popup.isVisible)

    view.textView.string = "{a,"
    view.textView.setSelectedRange(NSRange(location: 3, length: 0))
    view.updateCompletions()  // after "," there's no word being typed
    #expect(!view.popup.isVisible)
    #expect(view.textView(view.textView, doCommandBy: #selector(NSResponder.complete(_:))))
    #expect(view.popup.isVisible)
    view.textDidEndEditing(Notification(name: NSText.didEndEditingNotification))
    #expect(!view.popup.isVisible)

    view.popup.show(suggestions, below: .zero, in: window)
    #expect(view.popup.numberOfRows(in: NSTableView()) == 2)
    #expect(view.popup.tableView(NSTableView(), viewFor: nil, row: 0)?.accessibilityLabel() == "status, string 100%")
    view.popup.hide()
}

@MainActor
@Test("the SwiftUI field renders code with a placeholder", .tags(.snapshot), arguments: SnapshotAppearance.allCases)
func snapshotField(appearance: SnapshotAppearance) {
    struct Host: View {
        @State var filled = "{ status: 'paid', total: { $gt: 10 } }"
        @State var empty = ""
        var body: some View {
            VStack(spacing: 8) {
                CodeField(
                    text: $filled,
                    highlight: { _ in
                        [
                            SyntaxToken(range: 2..<8, role: .key), SyntaxToken(range: 10..<16, role: .string),
                            SyntaxToken(range: 26..<29, role: .operatorKey), SyntaxToken(range: 31..<33, role: .number),
                        ]
                    }, error: (29..<30, "Expected"), accessibilityLabel: "Filter")
                CodeField(
                    text: $empty, placeholder: "{ field: 'value' }", accessibilityLabel: "Sort",
                    accessibilityIdentifier: "sort")
            }
            .padding()
        }
    }
    assertHostedSnapshot(
        of: Host(), size: CGSize(width: 420, height: 110), appearance: appearance,
        as: .image(precision: 0.99, perceptualPrecision: 0.98), named: "field-\(appearance)")
}

@MainActor
@Test("a multi-line editor lets Return add a line; ⌘-Return still submits")
func returnInsertsNewline() {
    var submitted = 0
    let (view, _) = makeField(onSubmit: { submitted += 1 })
    view.configuration.returnInsertsNewline = true
    #expect(!view.textView(view.textView, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(submitted == 0)
    view.submit()
    #expect(submitted == 1)
}

@MainActor
@Test("⌘↩ in the text view submits; other keys type")
func commandReturnSubmits() {
    var submitted = 0
    let (view, window) = makeField(onSubmit: { submitted += 1 })
    window.makeFirstResponder(view.textView)
    func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: code)!
    }
    view.textView.keyDown(with: key(36, "\r", .command))
    view.textView.keyDown(with: key(76, "\u{3}", .command))
    #expect(submitted == 2)
    view.textView.keyDown(with: key(0, "a"))
    #expect(view.textView.string == "a" && submitted == 2)
}

// MARK: - Undo after text set in code (M31)

@MainActor
@Test("text replaced in code is one undoable step, so Undo never replays edits for text that's gone")
func programmaticReplaceUndoes() throws {
    let (view, window) = makeField()
    // The field's own history (`undoManager(for:)`); explicit groups, since a test's run loop doesn't turn.
    let undo = view.textUndoManager
    undo.removeAllActions()
    undo.groupsByEvent = false
    var reported: [String] = []
    view.onTextChange = { reported.append($0) }
    window.makeFirstResponder(view.textView)

    undo.beginUndoGrouping()
    view.textView.insertText("{status: 'paid'}", replacementRange: NSRange(location: 0, length: 0))
    undo.endUndoGrouping()
    #expect(reported == ["{status: 'paid'}"])

    // Clear Filter, a history pick, a link or an agent's show_query replace the text in code.
    undo.beginUndoGrouping()
    view.setText("")
    undo.endUndoGrouping()
    #expect(view.textView.string.isEmpty && reported.count == 1)  // not reported back as the user's edit

    undo.undo()  // used to raise NSRangeException: the typing's undo pointed past the end of ""
    #expect(view.textView.string == "{status: 'paid'}")
    #expect(reported.last == "{status: 'paid'}")  // the binding follows the undo
    undo.undo()
    #expect(view.textView.string.isEmpty)
    undo.redo()
    #expect(view.textView.string == "{status: 'paid'}")
}

// MARK: - Styling work per keystroke (M32)

/// Words are keywords, digit runs numbers, and "…" a string (an unterminated one runs to the end).
private func lex(_ text: String) -> [SyntaxToken] {
    let units = Array(text.utf16)
    var tokens: [SyntaxToken] = []
    var index = 0
    func isLetter(_ unit: UInt16) -> Bool { (65...90).contains(unit) || (97...122).contains(unit) }
    func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
    while index < units.count {
        let start = index
        if units[index] == 34 {
            index += 1
            while index < units.count, units[index] != 34 { index += 1 }
            index = min(index + 1, units.count)
            tokens.append(SyntaxToken(range: start..<index, role: .string))
        } else if isLetter(units[index]) {
            while index < units.count, isLetter(units[index]) { index += 1 }
            tokens.append(SyntaxToken(range: start..<index, role: .keyword))
        } else if isDigit(units[index]) {
            while index < units.count, isDigit(units[index]) { index += 1 }
            tokens.append(SyntaxToken(range: start..<index, role: .number))
        } else {
            index += 1
        }
    }
    return tokens
}

@MainActor
private func colour(_ view: CodeFieldView, at location: Int) -> NSColor? {
    view.textView.textStorage?.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor
}

@MainActor
@Test("a keystroke in a 5,000-line script re-colours only around the edit and sizes from at most maxLines lines")
func keystrokeWorkIsLocal() throws {
    let (view, _) = makeField()
    view.configuration.maxLines = 40
    view.configuration.highlight = lex
    let line = "  total: 12,\n"
    let script = String(repeating: line, count: 5_000)
    view.setText(script)
    #expect(view.lastStyledRange.length == (script as NSString).length)  // the whole text, once
    let passes = view.highlightCount

    let middle = 2_500 * (line as NSString).length + 4  // inside "total" on line 2,501
    view.textView.insertText("s", replacementRange: NSRange(location: middle, length: 0))
    #expect(view.highlightCount == passes + 1)  // tokenized once for the keystroke
    #expect(view.lastStyledRange.length < 20)  // re-coloured around the edit, not the script
    #expect(view.lastStyledRange.location <= middle && NSMaxRange(view.lastStyledRange) > middle)
    #expect(colour(view, at: middle) == CodeFieldView.color(for: .keyword))  // "totsal" is still a word
    #expect(colour(view, at: middle + 6) == CodeFieldView.color(for: .number))
    _ = view.fittingHeight
    #expect(view.textView.lastLineCountSteps <= 40)

    // SwiftUI hands over a new configuration on every update: unchanged, it restyles nothing.
    let before = view.highlightCount
    let same = view.configuration
    view.configuration = same
    view.setText(view.textView.string)
    #expect(view.highlightCount == before)
}

@MainActor
@Test("an edit that changes how the rest of the text reads re-colours the rest")
func editChangingLaterTokens() throws {
    let (view, _) = makeField()
    view.configuration.highlight = lex
    view.setText("a 1 b 2")
    #expect(colour(view, at: 2) == CodeFieldView.color(for: .number))
    view.textView.insertText("\"", replacementRange: NSRange(location: 0, length: 0))  // opens a string to the end
    #expect(view.lastStyledRange == NSRange(location: 0, length: 8))
    #expect(colour(view, at: 7) == CodeFieldView.color(for: .string))
    view.textView.insertText("\"", replacementRange: NSRange(location: 2, length: 0))  // closes it after "a"
    #expect(colour(view, at: 4) == CodeFieldView.color(for: .number))
    view.textView.insertText("x", replacementRange: NSRange(location: 9, length: 0))  // at the very end
    #expect(colour(view, at: 9) == CodeFieldView.color(for: .keyword))
}

@MainActor
@Test("a new font restyles everything; a new error moves only the mark")
func configurationChanges() throws {
    let (view, _) = makeField(text: "{a: 1}")
    let storage = try #require(view.textView.textStorage)
    let passes = view.highlightCount
    view.configuration.error = CodeFieldView.ErrorMark(range: 1..<2, message: "Bad key")
    #expect(view.highlightCount == passes)  // the error mark moves without re-tokenizing
    #expect(storage.attribute(.underlineStyle, at: 1, effectiveRange: nil) != nil)
    #expect(view.textView.toolTip == "Bad key")
    view.configuration.font = Typography.dataNSFont(DataFontSize(18))
    #expect(view.highlightCount == passes + 1)
    #expect((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 18)
    #expect(storage.attribute(.underlineStyle, at: 1, effectiveRange: nil) != nil)  // kept through the restyle
    // Typing next to the mark doesn't stretch it.
    view.textView.insertText("b", replacementRange: NSRange(location: 2, length: 0))
    #expect(storage.attribute(.underlineStyle, at: 2, effectiveRange: nil) == nil)
    view.viewDidChangeEffectiveAppearance()
    #expect(view.highlightCount == passes + 2)  // the keystroke only; colours are dynamic
}

@MainActor
@Test("several edits before the next styling pass are re-coloured together")
func mergedEdits() throws {
    let (view, _) = makeField()
    view.configuration.highlight = lex
    view.setText("one two three")
    let storage = try #require(view.textView.textStorage)
    // Two edits processed separately, then one styling pass (as an undo of a grouped change does).
    storage.replaceCharacters(in: NSRange(location: 8, length: 5), with: "3")
    storage.replaceCharacters(in: NSRange(location: 0, length: 3), with: "111")
    view.styleEdit()
    #expect(view.textView.string == "111 two 3")
    #expect(colour(view, at: 0) == CodeFieldView.color(for: .number))
    #expect(colour(view, at: 8) == CodeFieldView.color(for: .number))
    #expect(colour(view, at: 4) == CodeFieldView.color(for: .keyword))
    view.styleEdit()  // nothing pending: a full pass
    #expect(view.lastStyledRange.length == 9)
}

@MainActor
@Test("a field's typing and replaced text undo in the field, never on the window's stack")
func fieldOwnsUndoHistory() throws {
    // QA F-M12-1: actions on the window's undo manager outlived the field's text view, and ⌘Z crashed.
    let (view, window) = makeField(text: "{}")
    let undo = view.textUndoManager
    undo.removeAllActions()
    undo.groupsByEvent = false  // explicit groups: a test's run loop doesn't turn between "events"
    window.makeFirstResponder(view.textView)
    view.textView.setSelectedRange(NSRange(location: 1, length: 0))
    undo.beginUndoGrouping()
    view.textView.insertText("a", replacementRange: view.textView.selectedRange())
    undo.endUndoGrouping()
    undo.beginUndoGrouping()
    view.setText("{ b: 1 }")
    undo.endUndoGrouping()
    #expect(view.textView.undoManager === undo)
    #expect(window.undoManager?.canUndo != true)
    undo.undo()
    #expect(view.textView.string == "{a}")
    undo.undo()
    #expect(view.textView.string == "{}")
    // Edit ▸ Undo sends `undo:` up the responder chain: with the field focused it reaches the field's history.
    undo.redo()
    #expect(view.textView.string == "{a}")
    #expect(window.tryToPerform(Selector(("undo:")), with: nil))
    #expect(view.textView.string == "{}")
    view.removeFromSuperview()
    #expect(window.undoManager?.canUndo != true)
}

@MainActor
@Test("Tab moves on from a field that asks for it; a focus request focuses the field with its text selected")
func tabAndFocusRequests() {
    // QA F-M16-1: Tab in a query field typed a tab character.
    let (first, window) = makeField(text: "{a}")
    let second = CodeFieldView(frame: NSRect(x: 0, y: 40, width: 400, height: 30))
    window.contentView?.addSubview(second)
    first.configuration.tabMovesFocus = true
    first.textView.nextKeyView = second.textView
    second.textView.nextKeyView = first.textView
    window.makeFirstResponder(first.textView)
    first.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
    #expect(window.firstResponder === second.textView)
    #expect(first.textView.string == "{a}")
    // A code editor (the default) keeps the Tab.
    second.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
    #expect(second.textView.string == "\t")
    // ⇧Tab goes back.
    first.configuration.tabMovesFocus = true
    window.makeFirstResponder(first.textView)
    first.textView.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
    #expect(window.firstResponder === second.textView)

    first.takeFocus()
    #expect(window.firstResponder === first.textView)
    #expect(first.textView.selectedRange() == NSRange(location: 0, length: 3))
    // Asked before it's in a window: it takes focus once it is.
    let later = CodeFieldView(frame: NSRect(x: 0, y: 80, width: 400, height: 30))
    later.setText("x")
    later.takeFocus()
    window.contentView?.addSubview(later)
    #expect(window.firstResponder === later.textView)
}

@MainActor
@Test("text that only changes Unicode normalization still goes both ways")
func codeFieldNormalization() throws {
    // QA review Rm7: `==` treats "Café" composed and decomposed as equal, so the edit never reached the binding.
    let composed = "{ name: 'Caf\u{E9}' }"
    let decomposed = "{ name: 'Cafe\u{301}' }"
    var text = composed
    let binding = Binding(get: { text }, set: { text = $0 })
    let host = snapshotHost(
        CodeField(text: binding, placeholder: "{ }", highlight: { _ in [] }, accessibilityLabel: "Filter"),
        size: CGSize(width: 300, height: 40),
        appearance: .light)
    func field(in view: NSView) -> CodeFieldView? {
        if let match = view as? CodeFieldView { return match }
        return view.subviews.lazy.compactMap(field).first
    }
    let view = try #require(field(in: host))
    let whole = NSRange(location: 0, length: (view.textView.string as NSString).length)
    view.textView.insertText(decomposed, replacementRange: whole)
    #expect(Array(text.utf8) == Array(decomposed.utf8))
    view.setText(composed)
    #expect(Array(view.textView.string.utf8) == Array(composed.utf8))
}

@MainActor
@Test("taking keyboard focus tells the owner, once per focus")
func focusIsReported() {
    let (first, window) = makeField(text: "{a}")
    let second = CodeFieldView(frame: NSRect(x: 0, y: 40, width: 400, height: 30))
    window.contentView?.addSubview(second)
    var focused: [String] = []
    first.configuration.onFocus = { focused.append("first") }
    second.configuration.onFocus = { focused.append("second") }
    window.makeFirstResponder(first.textView)
    window.makeFirstResponder(second.textView)
    window.makeFirstResponder(first.textView)
    #expect(focused == ["first", "second", "first"])
}
