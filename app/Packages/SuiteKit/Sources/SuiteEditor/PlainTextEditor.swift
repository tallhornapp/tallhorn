import AppKit
import SuiteDesign
import SwiftUI

/// A multi-line plain-text editor for code and data (JSON, scripts) that keeps exactly what's typed.
///
/// SwiftUI's `TextEditor` leaves smart quotes, smart dashes and text replacement on, even with
/// `.autocorrectionDisabled()`, so typing `"a--b"` there gives `“a—b”`: a key that no longer parses, or a value saved
/// with a character the user never typed. Here every substitution, spelling and grammar check and link detection is
/// off. Unlike `CodeField` it doesn't colour or re-lay out the text on each keystroke, so long texts stay fast.
///
/// The view has no background or border of its own; style it with SwiftUI modifiers.
public struct PlainTextEditor: NSViewRepresentable {
    @Binding public var text: String
    public var fontSize: DataFontSize
    /// Read-only text can still be selected, copied and searched (⌘F).
    public var isEditable: Bool
    public var accessibilityLabel: String
    /// Set on the text view itself (a leaf), not on the scroll view around it.
    public var accessibilityIdentifier: String?
    /// Called when the text view stops being edited (focus moved elsewhere): a place to apply text that shouldn't
    /// take effect keystroke by keystroke.
    public var onEndEditing: (() -> Void)?

    public init(
        text: Binding<String>, fontSize: DataFontSize = .default, isEditable: Bool = true, accessibilityLabel: String,
        accessibilityIdentifier: String? = nil, onEndEditing: (() -> Void)? = nil
    ) {
        self._text = text
        self.fontSize = fontSize
        self.isEditable = isEditable
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.onEndEditing = onEndEditing
    }

    public func makeNSView(context: Context) -> PlainTextEditorView {
        let view = PlainTextEditorView()
        // The first text isn't an edit: there's nothing to undo back to.
        view.textView.string = text
        return view
    }

    public func updateNSView(_ view: PlainTextEditorView, context: Context) {
        // Set on every update, so the view always writes to the binding it shows now. Compared by bytes: text that
        // only changes Unicode normalization is still a change (`String ==` would call it equal).
        view.onTextChange = { [binding = $text] newText in
            if !binding.wrappedValue.utf8.elementsEqual(newText.utf8) { binding.wrappedValue = newText }
        }
        view.onEndEditing = onEndEditing
        view.configure(font: Typography.dataNSFont(fontSize), isEditable: isEditable)
        view.setText(text)
        view.textView.setAccessibilityLabel(accessibilityLabel)
        if let accessibilityIdentifier { view.textView.setAccessibilityIdentifier(accessibilityIdentifier) }
    }
}

/// The AppKit side of `PlainTextEditor`: a scroll view hosting a plain `NSTextView`.
public final class PlainTextEditorView: NSView, NSTextViewDelegate {
    public let textView = NSTextView()
    let scrollView = NSScrollView()
    var onTextChange: (String) -> Void = { _ in }
    var onEndEditing: (() -> Void)?
    /// Text edits' Undo history, owned by the editor (`undoManager(for:)`).
    let textUndoManager = UndoManager()

    override init(frame: NSRect) {
        super.init(frame: frame)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.enabledTextCheckingTypes = 0
        textView.smartInsertDeleteEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.font = Typography.dataNSFont()
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func layout() {
        super.layout()
        // Fill the visible height, so a click below short text still lands in the text view.
        let height = scrollView.contentSize.height
        guard textView.minSize.height != height else { return }
        textView.minSize = NSSize(width: 0, height: height)
        textView.sizeToFit()
    }

    /// Applies the font and editability only when they change: setting the font restyles the whole text.
    func configure(font: NSFont, isEditable: Bool) {
        if textView.font != font { textView.font = font }
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
    }

    /// Replaces the text unless the user's typing already produced it (the same bytes). The replacement goes through
    /// the text view's editing path, so it can be undone and leaves no undo action pointing into text that's gone.
    func setText(_ text: String) {
        guard !textView.string.utf8.elementsEqual(text.utf8) else { return }
        let wasEditable = textView.isEditable
        textView.isEditable = true
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        if textView.shouldChangeText(in: whole, replacementString: text) {
            textView.replaceCharacters(in: whole, with: text)
            textView.didChangeText()
        }
        textView.isEditable = wasEditable
    }

    // MARK: NSTextViewDelegate

    /// The editor's own Undo history. On the window's undo manager, typing would leave actions that target this text
    /// view after SwiftUI removes it, and ⌘Z would then message a freed object and crash.
    public func undoManager(for view: NSTextView) -> UndoManager? { textUndoManager }

    public func textDidChange(_ notification: Notification) {
        onTextChange(textView.string)
    }

    public func textDidEndEditing(_ notification: Notification) {
        onEndEditing?()
    }
}
