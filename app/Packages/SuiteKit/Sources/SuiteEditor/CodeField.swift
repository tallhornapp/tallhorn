import AppKit
import SuiteDesign
import SwiftUI

/// The role of a token for syntax colouring. Colours come from `ValueTypePalette`, so code and data look the same.
nonisolated public enum SyntaxRole: Sendable, Hashable {
    case key, string, number, keyword, function, regex, comment, operatorKey, punctuation, plain, invalid

    var valueKind: ValueKind? {
        switch self {
        case .string, .regex: .string
        case .number: .number
        case .keyword: .boolean
        case .function: .identifier
        case .operatorKey: .object
        case .key, .punctuation, .plain, .comment, .invalid: nil
        }
    }
}

/// A coloured range of text, in UTF-16 offsets (what `NSString` and the parsers use).
nonisolated public struct SyntaxToken: Sendable, Hashable {
    public var range: Range<Int>
    public var role: SyntaxRole

    public init(range: Range<Int>, role: SyntaxRole) {
        self.range = range
        self.role = role
    }
}

/// One autocomplete suggestion.
nonisolated public struct CompletionSuggestion: Sendable, Hashable, Identifiable {
    public var label: String
    /// Replaces `replacementRange` when accepted.
    public var insertText: String
    /// Secondary text, e.g. a field's types ("string 80% · int32 20%").
    public var detail: String?
    public var symbolName: String
    public var replacementRange: Range<Int>
    public var id: String { label + "\u{0}" + insertText }

    public init(
        label: String, insertText: String, detail: String? = nil, symbolName: String = "textformat",
        replacementRange: Range<Int>
    ) {
        self.label = label
        self.insertText = insertText
        self.detail = detail
        self.symbolName = symbolName
        self.replacementRange = replacementRange
    }
}

/// An editable code field for short snippets (a query filter, a sort): syntax colouring, an error underline,
/// autocomplete and ⌘↩ to submit. Grows from one line up to `maxLines`, or fills the height it's offered and
/// scrolls (`fillsHeight`) when it's a pane's whole editor.
public struct CodeField: NSViewRepresentable {
    @Binding public var text: String
    public var placeholder: String
    public var fontSize: DataFontSize
    public var maxLines: Int
    /// Take all the height offered instead of fitting the text.
    public var fillsHeight: Bool
    public var highlight: (String) -> [SyntaxToken]
    /// UTF-16 range to underline as an error, with the message shown as a tooltip.
    public var error: (range: Range<Int>, message: String)?
    public var completions: ((String, Int) -> [CompletionSuggestion])?
    public var onSubmit: () -> Void
    /// Return adds a line (a multi-line editor); ⌘↩ still submits. Off by default: Return submits, as in a query bar.
    public var returnInsertsNewline: Bool
    /// Tab and ⇧Tab move to the next and previous control, as in a text field (⌥Tab still types a tab). Off by
    /// default: an editor for code takes the Tab.
    public var tabMovesFocus: Bool
    /// Raise it to give the field keyboard focus, with its text selected (a menu command, Tab from elsewhere). The
    /// value when the field appears isn't a request.
    public var focusRequest: Int
    /// Called when the field takes keyboard focus (a click into it, Tab), e.g. to select what the field belongs to.
    public var onFocus: () -> Void
    /// Off: the text can be read, selected and copied, not changed.
    public var isEditable: Bool
    public var accessibilityLabel: String
    public var accessibilityIdentifier: String?

    public init(
        text: Binding<String>, placeholder: String = "", fontSize: DataFontSize = .default, maxLines: Int = 4,
        fillsHeight: Bool = false, highlight: @escaping (String) -> [SyntaxToken] = { _ in [] },
        error: (range: Range<Int>, message: String)? = nil,
        completions: ((String, Int) -> [CompletionSuggestion])? = nil, onSubmit: @escaping () -> Void = {},
        returnInsertsNewline: Bool = false, tabMovesFocus: Bool = false, focusRequest: Int = 0,
        onFocus: @escaping () -> Void = {}, isEditable: Bool = true, accessibilityLabel: String,
        accessibilityIdentifier: String? = nil
    ) {
        self.onFocus = onFocus
        self.isEditable = isEditable
        self.returnInsertsNewline = returnInsertsNewline
        self.tabMovesFocus = tabMovesFocus
        self.focusRequest = focusRequest
        self._text = text
        self.placeholder = placeholder
        self.fontSize = fontSize
        self.maxLines = maxLines
        self.fillsHeight = fillsHeight
        self.highlight = highlight
        self.error = error
        self.completions = completions
        self.onSubmit = onSubmit
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public func makeNSView(context: Context) -> CodeFieldView {
        let view = CodeFieldView()
        view.onTextChange = { [binding = $text] newText in
            // By bytes: `==` treats canonically equivalent text as equal, so a composed/decomposed edit would never
            // reach the binding and what's sent would differ from what's typed (as in `PlainTextEditor`).
            if !binding.wrappedValue.utf8.elementsEqual(newText.utf8) { binding.wrappedValue = newText }
        }
        view.handledFocusRequest = focusRequest
        return view
    }

    public func updateNSView(_ view: CodeFieldView, context: Context) {
        view.configuration = CodeFieldView.Configuration(
            placeholder: placeholder, font: Typography.dataNSFont(fontSize), maxLines: maxLines,
            fillsHeight: fillsHeight, highlight: highlight,
            error: error.map { CodeFieldView.ErrorMark(range: $0.range, message: $0.message) },
            completions: completions, onSubmit: onSubmit, onFocus: onFocus, returnInsertsNewline: returnInsertsNewline,
            tabMovesFocus: tabMovesFocus)
        view.setText(text)
        view.textView.isEditable = isEditable
        view.textView.isSelectable = true
        if focusRequest != view.handledFocusRequest {
            view.handledFocusRequest = focusRequest
            view.takeFocus()
        }
        view.textView.setAccessibilityLabel(accessibilityLabel)
        if let accessibilityIdentifier { view.textView.setAccessibilityIdentifier(accessibilityIdentifier) }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeFieldView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? 200,
            height: Self.height(
                proposed: proposal.height, fitting: nsView.fittingHeight, oneLine: nsView.oneLineHeight,
                fillsHeight: fillsHeight))
    }

    /// The offered height when filling (never less than one line), else the text's height. A filling field scrolls
    /// whatever doesn't fit: asking for its text's height instead ran a long script out of its pane, over the
    /// controls above and below it.
    static func height(proposed: CGFloat?, fitting: CGFloat, oneLine: CGFloat, fillsHeight: Bool) -> CGFloat {
        guard fillsHeight, let proposed, proposed.isFinite else { return fitting }
        return max(proposed, oneLine)
    }
}

/// The AppKit side of `CodeField`: a scroll view hosting a `CodeFieldTextView`, plus the completion popup.
///
/// Styling is incremental: a keystroke re-colours only the tokens that changed around the edit, and a new
/// configuration (SwiftUI makes one on every update) restyles only when the font or the error mark changed. A
/// 5,000-line script stays as fast to type in as a one-line filter.
public final class CodeFieldView: NSView, NSTextViewDelegate, NSTextStorageDelegate {
    public struct ErrorMark: Equatable {
        public var range: Range<Int>
        public var message: String
    }

    struct Configuration {
        var placeholder = ""
        var font = Typography.dataNSFont()
        var maxLines = 4
        var fillsHeight = false
        /// Assumed to be a pure function of the text: a new closure with the same behaviour doesn't restyle.
        var highlight: (String) -> [SyntaxToken] = { _ in [] }
        var error: ErrorMark?
        var completions: ((String, Int) -> [CompletionSuggestion])?
        var onSubmit: () -> Void = {}
        var onFocus: () -> Void = {}
        var returnInsertsNewline = false
        var tabMovesFocus = false
    }

    public let textView = CodeFieldTextView()
    let scrollView = NSScrollView()
    let popup = CompletionPopup()
    var onTextChange: (String) -> Void = { _ in }
    /// Set while inserting an accepted suggestion, so the edit doesn't immediately reopen the list.
    private var isAcceptingCompletion = false
    /// Set while the text is replaced in code: the change isn't the user's, so it isn't reported back.
    private var isSettingText = false
    private var hasStyled = false
    /// The tokens the text is coloured with, in its current coordinates.
    private var tokens: [SyntaxToken] = []
    /// Characters edited since the last styling pass (in the current text) and the net change in length.
    private var pendingEdit: (range: NSRange, delta: Int)?
    /// The range the last styling pass re-coloured (tests check that a keystroke stays local).
    private(set) var lastStyledRange = NSRange(location: 0, length: 0)
    /// How many times the text was tokenized.
    private(set) var highlightCount = 0
    var configuration = Configuration() {
        didSet {
            textView.placeholder = configuration.placeholder
            let fontChanged = configuration.font != oldValue.font
            if fontChanged || !hasStyled {
                textView.font = configuration.font
                textView.typingAttributes = baseAttributes
                styleAll()
            } else if configuration.error != oldValue.error {
                markError()
            }
            if fontChanged || configuration.maxLines != oldValue.maxLines
                || configuration.fillsHeight != oldValue.fillsHeight
            {
                invalidateIntrinsicContentSize()
            }
        }
    }

    /// Text edits' Undo history, owned by the field (`undoManager(for:)`).
    let textUndoManager = UndoManager()
    /// The last `CodeField.focusRequest` acted on.
    var handledFocusRequest = 0
    /// Focus was asked for before the field was in a window.
    private var focusWhenInWindow = false

    /// Makes the text view first responder with its text selected, now or once the field is in a window.
    func takeFocus() {
        guard let window else {
            focusWhenInWindow = true
            return
        }
        focusWhenInWindow = false
        if window.makeFirstResponder(textView) { textView.selectAll(nil) }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if focusWhenInWindow, window != nil { takeFocus() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.owner = self

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        updateBorder()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The text's colours are dynamic and follow the appearance by themselves; the layer's don't.
        updateBorder()
    }

    func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor =
                (configuration.error == nil ? NSColor.separatorColor : NSColor.systemRed).cgColor
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        }
    }

    /// Height for the current text: one line minimum, `maxLines` maximum (then it scrolls).
    var fittingHeight: CGFloat {
        height(lines: max(1, textView.lineCount(upTo: configuration.maxLines)))
    }

    /// Height for one line, whatever the text: the least a filling field shrinks to.
    var oneLineHeight: CGFloat { height(lines: 1) }

    private func height(lines: Int) -> CGFloat {
        let lineHeight = ceil(configuration.font.ascender - configuration.font.descender + configuration.font.leading)
        let inset = textView.textContainerInset.height * 2
        return CGFloat(lines) * lineHeight + inset + 2
    }

    /// A filling field has no height of its own. Reporting its text's height here made Auto Layout stretch the scroll
    /// view to that height inside the shorter frame SwiftUI gave the field, and the extra ran off the field's top,
    /// where the start of the text couldn't be scrolled to.
    public override var intrinsicContentSize: NSSize {
        NSSize(
            width: NSView.noIntrinsicMetric,
            height: configuration.fillsHeight ? NSView.noIntrinsicMetric : fittingHeight)
    }

    /// Replaces the text unless the user's edit already produced it (keeps the caret still while typing).
    ///
    /// The replacement is an edit like the user's, so Undo steps back to the previous text: setting `string`
    /// directly would leave undo actions for text that's no longer there, and ⌘Z would raise an out-of-range
    /// exception or mangle the text.
    func setText(_ text: String) {
        guard !textView.string.utf8.elementsEqual(text.utf8) else { return }
        let range = NSRange(location: 0, length: (textView.string as NSString).length)
        isSettingText = true
        defer { isSettingText = false }
        // Its own step: not merged into the typing before it.
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(in: range, replacementString: text) else { return }
        textView.replaceCharacters(in: range, with: text)
        textView.didChangeText()
        textView.breakUndoCoalescing()
        styleAll()
        // New text starts at its top: showing the caret before the field has a size scrolls past the top inset.
        textView.scroll(.zero)
        invalidateIntrinsicContentSize()
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: configuration.font, .foregroundColor: NSColor.labelColor]
    }

    /// Colours the whole text and draws the error mark (a new text, font or highlighter).
    func styleAll() {
        guard let storage = textView.textStorage else { return }
        hasStyled = true
        pendingEdit = nil
        tokens = highlight()
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: full)
        colour(full, in: storage)
        storage.endEditing()
        lastStyledRange = full
        textView.toolTip = configuration.error?.message
        updateBorder()
    }

    /// After an edit: re-colours only the stretch where the tokens changed, around the edited characters (the
    /// rest of the text keeps its colours, which moved with it).
    func styleEdit() {
        guard let storage = textView.textStorage, let edit = pendingEdit else { return styleAll() }
        pendingEdit = nil
        let old = tokens
        tokens = highlight()
        let editEnd = NSMaxRange(edit.range)
        let oldEditEnd = editEnd - edit.delta
        var prefix = 0
        while prefix < old.count, prefix < tokens.count, old[prefix] == tokens[prefix],
            old[prefix].range.upperBound <= edit.range.location
        {
            prefix += 1
        }
        var suffix = 0
        while suffix < old.count - prefix, suffix < tokens.count - prefix {
            let before = old[old.count - 1 - suffix]
            let after = tokens[tokens.count - 1 - suffix]
            guard before.range.lowerBound >= oldEditEnd, after.role == before.role,
                after.range == (before.range.lowerBound + edit.delta)..<(before.range.upperBound + edit.delta)
            else { break }
            suffix += 1
        }
        let changed = tokens[prefix..<(tokens.count - suffix)]
        let start = min(edit.range.location, changed.first?.range.lowerBound ?? edit.range.location)
        let end = max(editEnd, changed.last?.range.upperBound ?? editEnd)
        let span = NSIntersectionRange(
            NSRange(location: start, length: end - start), NSRange(location: 0, length: storage.length))
        storage.beginEditing()
        storage.addAttributes(baseAttributes, range: span)
        colour(span, in: storage)
        storage.endEditing()
        lastStyledRange = span
    }

    /// The error mark changed: moves the underline and the tooltip.
    func markError() {
        guard let storage = textView.textStorage else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.underlineStyle, range: full)
        storage.removeAttribute(.underlineColor, range: full)
        if let mark = errorRange() { storage.addAttributes(Self.errorAttributes, range: mark) }
        storage.endEditing()
        textView.toolTip = configuration.error?.message
        updateBorder()
    }

    private func highlight() -> [SyntaxToken] {
        highlightCount += 1
        return configuration.highlight(textView.string)
    }

    /// Token colours and the error underline inside `range` (the text there already has the base attributes).
    private func colour(_ range: NSRange, in storage: NSTextStorage) {
        guard range.length > 0 else { return }
        let length = storage.length
        storage.removeAttribute(.underlineStyle, range: range)
        storage.removeAttribute(.underlineColor, range: range)
        for token in tokens where token.range.upperBound > range.location && token.range.lowerBound < NSMaxRange(range)
        {
            let tokenRange = NSRange(location: token.range.lowerBound, length: token.range.count)
            guard tokenRange.location >= 0, NSMaxRange(tokenRange) <= length else { continue }
            storage.addAttribute(
                .foregroundColor, value: Self.color(for: token.role), range: NSIntersectionRange(tokenRange, range))
        }
        if let mark = errorRange(), NSIntersectionRange(mark, range).length > 0 {
            storage.addAttributes(Self.errorAttributes, range: NSIntersectionRange(mark, range))
        }
    }

    static let errorAttributes: [NSAttributedString.Key: Any] = [
        .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
        .underlineColor: NSColor.systemRed,
    ]

    /// Where the error mark goes in the current text; an empty range (end of input) still marks the last character.
    private func errorRange() -> NSRange? {
        guard let error = configuration.error else { return nil }
        let length = (textView.string as NSString).length
        let start = min(max(0, error.range.lowerBound), length)
        let end = min(max(error.range.upperBound, start + 1), length)
        let range =
            start < end
            ? NSRange(location: start, length: end - start)
            : NSRange(location: max(0, length - 1), length: min(1, length))
        return range.length > 0 ? range : nil
    }

    // MARK: NSTextStorageDelegate

    public func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        guard let pending = pendingEdit else {
            pendingEdit = (editedRange, delta)
            return
        }
        // Several edits before the next styling pass (an undo group, autocorrection): one range covering them all,
        // with the earlier one moved to where its text is now.
        let replacedEnd = NSMaxRange(editedRange) - delta  // the end of what this edit replaced, before it
        func moved(_ position: Int) -> Int {
            if position <= editedRange.location { return position }
            return position >= replacedEnd ? position + delta : NSMaxRange(editedRange)
        }
        let start = moved(pending.range.location)
        let end = moved(NSMaxRange(pending.range))
        let earlier = NSRange(location: start, length: max(0, end - start))
        pendingEdit = (NSUnionRange(earlier, editedRange), pending.delta + delta)
    }

    static func color(for role: SyntaxRole) -> NSColor {
        switch role {
        case .comment, .punctuation: .secondaryLabelColor
        case .invalid: .systemRed
        case .key, .plain: .labelColor
        default: role.valueKind.map(ValueTypePalette.nsColor(for:)) ?? .labelColor
        }
    }

    // MARK: NSTextViewDelegate

    /// The field's own Undo history. On the window's undo manager, typing (and `setText`) would leave actions that
    /// target this text view after SwiftUI removes it, and ⌘Z would then message a freed object and crash.
    public func undoManager(for view: NSTextView) -> UndoManager? { textUndoManager }

    public func textDidChange(_ notification: Notification) {
        guard !isSettingText else { return }
        onTextChange(textView.string)
        styleEdit()
        invalidateIntrinsicContentSize()
        if !isAcceptingCompletion { updateCompletions() }
    }

    public func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if popup.isVisible {
            switch selector {
            case #selector(NSResponder.moveDown(_:)):
                popup.move(by: 1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                popup.move(by: -1)
                return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                acceptCompletion()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                popup.hide()
                return true
            default:
                break
            }
        }
        switch selector {
        case #selector(NSResponder.insertTab(_:)) where configuration.tabMovesFocus:
            window?.selectNextKeyView(nil)
            return true
        case #selector(NSResponder.insertBacktab(_:)) where configuration.tabMovesFocus:
            window?.selectPreviousKeyView(nil)
            return true
        case #selector(NSResponder.insertNewline(_:)):  // ↩ runs; ⌥↩ (insertNewlineIgnoringFieldEditor) adds a line
            if configuration.returnInsertsNewline { return false }  // the text view inserts the line; ⌘↩ runs
            submit()
            return true
        case #selector(NSResponder.complete(_:)):  // ⌥⎋ / F5: show suggestions on demand
            updateCompletions(force: true)
            return true
        default:
            return false
        }
    }

    public func textDidEndEditing(_ notification: Notification) {
        popup.hide()
    }

    /// ⌘↩ from the text view.
    func submit() {
        popup.hide()
        configuration.onSubmit()
    }

    // MARK: Completion

    func updateCompletions(force: Bool = false) {
        guard let provider = configuration.completions, window != nil else { return popup.hide() }
        let cursor = textView.selectedRange().location
        let suggestions = provider(textView.string, cursor)
        guard !suggestions.isEmpty, force || isTypingWord(at: cursor) else { return popup.hide() }
        popup.show(suggestions, below: caretRect(), in: window)
        popup.onAccept = { [weak self] in self?.accept($0) }
    }

    /// Suggestions appear while a word is being typed, not after every keystroke (e.g. not after `,`).
    private func isTypingWord(at cursor: Int) -> Bool {
        let text = textView.string as NSString
        guard cursor > 0, cursor <= text.length else { return false }
        let character = text.character(at: cursor - 1)
        guard let scalar = UnicodeScalar(character) else { return false }
        return CharacterSet.alphanumerics.contains(scalar) || scalar == "$" || scalar == "_" || scalar == "."
    }

    func acceptCompletion() {
        if let suggestion = popup.selected { accept(suggestion) }
    }

    func accept(_ suggestion: CompletionSuggestion) {
        popup.hide()
        let length = (textView.string as NSString).length
        let start = min(max(0, suggestion.replacementRange.lowerBound), length)
        let end = min(max(start, suggestion.replacementRange.upperBound), length)
        let range = NSRange(location: start, length: end - start)
        isAcceptingCompletion = true
        defer { isAcceptingCompletion = false }
        if textView.shouldChangeText(in: range, replacementString: suggestion.insertText) {
            textView.replaceCharacters(in: range, with: suggestion.insertText)
            textView.didChangeText()
        }
    }

    private func caretRect() -> NSRect {
        let range = textView.selectedRange()
        let screenRect = textView.firstRect(forCharacterRange: range, actualRange: nil)
        return screenRect
    }
}

/// The text view: ⌘↩ submits, and it draws a placeholder when empty.
public final class CodeFieldTextView: NSTextView {
    weak var owner: CodeFieldView?

    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { owner?.configuration.onFocus() }
        return became
    }
    var placeholder = "" {
        didSet { if placeholder != oldValue { needsDisplay = true } }
    }

    /// NSTextView scrolls its selection into view when it's resized, which took text at its top past the top inset
    /// when the field got its width. Only a new width counts: typing grows the height, and has to follow the caret.
    public override func setFrameSize(_ newSize: NSSize) {
        let staysAtTop = newSize.width != frame.width && enclosingScrollView?.contentView.bounds.minY == 0
        super.setFrameSize(newSize)
        if staysAtTop { scroll(.zero) }
    }

    /// Lines examined by the last `lineCount(upTo:)` (tests check it stays within the limit).
    private(set) var lastLineCountSteps = 0

    /// The number of lines the text shows, counting up to `limit` only: the field never needs more to size itself,
    /// so a long script isn't laid out from top to bottom on every keystroke. Hard lines are counted first (no
    /// layout); only text with fewer than `limit` of them is laid out to count wrapped lines.
    func lineCount(upTo limit: Int) -> Int {
        let text = string as NSString
        var hardLines = 0
        var location = 0
        lastLineCountSteps = 0
        while location < text.length, hardLines < limit {
            location = NSMaxRange(text.lineRange(for: NSRange(location: location, length: 0)))
            hardLines += 1
            lastLineCountSteps += 1
        }
        if string.hasSuffix("\n") { hardLines += 1 }
        guard hardLines < limit else { return limit }
        guard let layoutManager, let textContainer else { return max(1, hardLines) }
        layoutManager.ensureLayout(for: textContainer)
        var count = 0
        var index = 0
        let glyphs = layoutManager.numberOfGlyphs
        while index < glyphs, count < limit {
            var range = NSRange()
            layoutManager.lineFragmentRect(forGlyphAt: index, effectiveRange: &range)
            index = NSMaxRange(range)
            count += 1
            lastLineCountSteps += 1
        }
        if string.hasSuffix("\n") { count += 1 }
        return min(limit, max(1, count))
    }

    public override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76 {  // ⌘↩ / ⌘⌤
            owner?.submit()
            return
        }
        super.keyDown(with: event)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? Typography.dataNSFont(), .foregroundColor: NSColor.placeholderTextColor,
        ]
        let origin = NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: attributes)
    }
}

/// A small non-activating panel under the caret listing completion suggestions.
final class CompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var suggestions: [CompletionSuggestion] = []
    private(set) var selectedIndex = 0
    var onAccept: (CompletionSuggestion) -> Void = { _ in }
    private var panel: NSPanel?
    private let tableView = NSTableView()

    var isVisible: Bool { panel?.isVisible == true }
    var selected: CompletionSuggestion? {
        suggestions.indices.contains(selectedIndex) ? suggestions[selectedIndex] : nil
    }

    func show(_ suggestions: [CompletionSuggestion], below caret: NSRect, in window: NSWindow?) {
        self.suggestions = Array(suggestions.prefix(50))
        selectedIndex = 0
        let panel = self.panel ?? makePanel()
        self.panel = panel
        tableView.reloadData()
        tableView.selectRowIndexes([0], byExtendingSelection: false)
        let rows = CGFloat(min(self.suggestions.count, 8))
        let size = NSSize(width: 320, height: rows * tableView.rowHeight + 8)
        panel.setFrame(
            NSRect(x: caret.minX, y: caret.minY - size.height - 4, width: size.width, height: size.height),
            display: true)
        if panel.parent == nil { window?.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func move(by delta: Int) {
        guard !suggestions.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + suggestions.count) % suggestions.count
        tableView.selectRowIndexes([selectedIndex], byExtendingSelection: false)
        tableView.scrollRowToVisible(selectedIndex)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 8
        effect.layer?.masksToBounds = true

        let column = NSTableColumn(identifier: .init("suggestion"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 22
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(clicked)
        tableView.setAccessibilityLabel(String(localized: "suite.codeField.suggestions", defaultValue: "Suggestions"))

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -4),
        ])
        panel.contentView = effect
        return panel
    }

    @objc private func clicked() {
        let row = tableView.clickedRow
        guard suggestions.indices.contains(row) else { return }
        onAccept(suggestions[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { suggestions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let suggestion = suggestions[row]
        let cell = NSTableCellView()
        let icon = NSImageView(
            image: NSImage(systemSymbolName: suggestion.symbolName, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: suggestion.label)
        label.font = Typography.dataNSFont()
        label.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: suggestion.detail ?? "")
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.alignment = .right
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, label, detail])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.setAccessibilityLabel([suggestion.label, suggestion.detail].compactMap { $0 }.joined(separator: ", "))
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if tableView.selectedRow >= 0 { selectedIndex = tableView.selectedRow }
    }
}
