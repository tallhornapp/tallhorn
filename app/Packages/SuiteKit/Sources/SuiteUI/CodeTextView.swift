import AppKit
import SuiteDesign
import SwiftUI

/// How a highlighted range of code is colored. Values use the shared `ValueTypePalette`, so the JSON view
/// matches the grid and the tree.
nonisolated public enum CodeTokenStyle: Hashable, Sendable {
    /// An object key / field name.
    case key
    /// Braces, brackets, commas and colons.
    case punctuation
    /// A literal value of the given kind.
    case value(ValueKind)
}

/// One highlighted range (UTF-16 offsets into the text, as `NSString` uses).
nonisolated public struct CodeHighlight: Hashable, Sendable {
    public var range: NSRange
    public var style: CodeTokenStyle

    public init(range: NSRange, style: CodeTokenStyle) {
        self.range = range
        self.style = style
    }
}

/// Everything a `CodeTextView` shows. The app tokenizes (off the main actor for big texts); the view only
/// applies colors. `revision` changes whenever the content does.
nonisolated public struct CodeTextContent: Equatable, Sendable {
    public var revision: Int
    public var text: String
    /// Highlights in location order (a tokenizer's natural output). Order matters for speed, not correctness:
    /// the view colors the first screenfuls synchronously and the rest in document order. Out-of-bounds and
    /// empty ranges are ignored.
    public var highlights: [CodeHighlight]
    /// "Show All" on a folded text stays in effect while this stays the same (e.g. a document id);
    /// nil → every revision folds again.
    public var identity: String?

    public init(revision: Int, text: String, highlights: [CodeHighlight] = [], identity: String? = nil) {
        self.revision = revision
        self.text = text
        self.highlights = highlights
        self.identity = identity
    }

    public static let empty = CodeTextContent(revision: 0, text: "")
}

/// A read-only, selectable code viewer (TextKit 2 NSTextView) with app-supplied highlighting, the standard
/// find bar (⌘F), copy, a line-wrapping toggle, and a "Show All" placeholder for texts over `foldThreshold`
/// bytes (DOC-03 folds documents over 1 MB by default).
public struct CodeTextView: NSViewControllerRepresentable {
    public var content: CodeTextContent
    public var dataFontSize: DataFontSize
    public var wrapsLines: Bool
    /// UTF-8 byte count above which the text starts folded; nil never folds.
    public var foldThreshold: Int?
    public var accessibilityLabel: String
    /// Set when `revision` only grows: a late, older revision is then ignored instead of replacing newer text.
    public var ignoresOlderRevisions: Bool
    /// Raise it to give the text keyboard focus (a menu command); the value it appears with isn't a request.
    public var focusRequest: Int

    public init(
        content: CodeTextContent, dataFontSize: DataFontSize = .default, wrapsLines: Bool = true,
        foldThreshold: Int? = CodeTextController.defaultFoldThreshold, accessibilityLabel: String? = nil,
        ignoresOlderRevisions: Bool = false, focusRequest: Int = 0
    ) {
        self.focusRequest = focusRequest
        self.content = content
        self.dataFontSize = dataFontSize
        self.wrapsLines = wrapsLines
        self.foldThreshold = foldThreshold
        self.accessibilityLabel = accessibilityLabel ?? String(localized: "suite.codeText.code", defaultValue: "Code")
        self.ignoresOlderRevisions = ignoresOlderRevisions
    }

    public func makeNSViewController(context: Context) -> CodeTextController { CodeTextController() }

    /// A large text still arriving stops arriving when the view goes.
    public static func dismantleNSViewController(_ controller: CodeTextController, coordinator: ()) {
        controller.stopRendering()
    }

    public func updateNSViewController(_ controller: CodeTextController, context: Context) {
        controller.foldThreshold = foldThreshold
        controller.dataFontSize = dataFontSize
        controller.wrapsLines = wrapsLines
        controller.ignoresOlderRevisions = ignoresOlderRevisions
        controller.textView.setAccessibilityLabel(accessibilityLabel)
        controller.apply(content)
        controller.focusRequests.update(focusRequest, focus: controller.textView)
    }
}

/// The AppKit side of `CodeTextView`.
///
/// Large texts: TextKit 2 lays out only the viewport, so setting 1 MB+ of text is cheap. Coloring is the
/// expensive part (one attribute run per token), so highlights that start in the first
/// `initialHighlightLength` characters are applied to the attributed string before it is installed (no
/// layout yet, so this is fast), and the rest are applied in batches of `highlightBatchSize`, one batch per
/// main-queue turn, so the window stays responsive. A new `apply` cancels batches still pending.
public final class CodeTextController: NSViewController {
    public static let defaultFoldThreshold = 1_000_000

    public let textView = CodeNSTextView(usingTextLayoutManager: true)
    let focusRequests = FocusRequestHandler()
    public let scrollView = NSScrollView()
    /// Shown instead of the text while folded.
    public let foldedView = NSStackView()
    let foldedTitle = NSTextField(labelWithString: "")
    let foldedMessage = NSTextField(wrappingLabelWithString: "")
    public let showAllButton = NSButton()

    public private(set) var content = CodeTextContent.empty
    public private(set) var isFolded = false
    /// Number of times text was installed in the text view (tests assert unchanged content doesn't).
    public private(set) var renderCount = 0
    /// Highlights applied so far for the current text.
    public private(set) var appliedHighlightCount = 0
    public var foldThreshold: Int? = defaultFoldThreshold
    /// Set when `revision` only grows: a late, older revision is then ignored instead of replacing newer text.
    public var ignoresOlderRevisions = false
    public var initialHighlightLength = 65_536
    public var highlightBatchSize = 4_096
    /// Texts longer than this (UTF-16 units) are installed `progressiveChunkLength` at a time, one piece per main-queue
    /// turn: installing 10 MB at once kept the main thread busy for seconds (QA F-M5-7).
    public var progressiveThreshold = 1_048_576
    public var progressiveChunkLength = 262_144
    /// How much of the text is in the text view (the whole text, except while a large one is still being installed).
    public private(set) var installedLength = 0
    public var pasteboard: NSPasteboard {
        get { textView.pasteboard }
        set { textView.pasteboard = newValue }
    }
    public var dataFontSize = DataFontSize.default {
        didSet {
            guard dataFontSize != oldValue else { return }
            applyFont()
        }
    }
    public var wrapsLines = true {
        didSet {
            guard wrapsLines != oldValue else { return }
            applyWrapping()
        }
    }

    private var hasApplied = false
    private var showAllIdentity: String??
    private var highlightTask: Task<Void, Never>?
    private var colorCache: [CodeTokenStyle: NSColor] = [:]

    public override func loadView() {
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.allowsUndo = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: Spacing.s, height: Spacing.s)
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel(String(localized: "suite.codeText.code", defaultValue: "Code"))

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        buildFoldedView()

        let container = NSView()
        for subview in [scrollView, foldedView] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            foldedView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            foldedView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            foldedView.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            foldedView.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: Spacing.xl),
        ])
        foldedView.isHidden = true
        view = container
        applyWrapping()
        applyFont()
    }

    private func buildFoldedView() {
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
            .applying(.init(hierarchicalColor: .secondaryLabelColor))
        foldedTitle.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 2)
        foldedTitle.alignment = .center
        foldedMessage.font = .systemFont(ofSize: NSFont.systemFontSize)
        foldedMessage.textColor = .secondaryLabelColor
        foldedMessage.alignment = .center
        showAllButton.bezelStyle = .push
        showAllButton.target = self
        showAllButton.action = #selector(showAllClicked(_:))
        foldedView.orientation = .vertical
        foldedView.alignment = .centerX
        foldedView.spacing = Spacing.s
        for subview in [image, foldedTitle, foldedMessage, showAllButton] as [NSView] {
            foldedView.addArrangedSubview(subview)
        }
        foldedView.setCustomSpacing(Spacing.l, after: foldedMessage)
    }

    // MARK: Applying content

    /// Shows `newContent`. Cheap and idempotent: nothing happens unless `revision` changed.
    public func apply(_ newContent: CodeTextContent) {
        loadViewIfNeeded()
        guard !hasApplied || newContent.revision != content.revision else { return }
        if hasApplied, ignoresOlderRevisions, newContent.revision < content.revision { return }
        hasApplied = true
        content = newContent
        let bytes = newContent.text.utf8.count
        let shownAll = showAllIdentity.map { $0 != nil && $0 == newContent.identity } ?? false
        if !shownAll { showAllIdentity = nil }
        if let foldThreshold, bytes > foldThreshold, !shownAll {
            fold(bytes: bytes)
        } else {
            render()
        }
    }

    /// Leaves the folded placeholder and shows the whole text.
    public func showAll() {
        guard isFolded else { return }
        showAllIdentity = .some(content.identity)
        render()
    }

    @objc func showAllClicked(_ sender: Any?) { showAll() }

    /// Stops installing and coloring the text (the view is going away).
    public func stopRendering() {
        highlightTask?.cancel()
        highlightTask = nil
        textView.pendingText = nil
    }

    private func fold(bytes: Int) {
        highlightTask?.cancel()
        textView.pendingText = nil
        isFolded = true
        textView.textStorage?.setAttributedString(NSAttributedString())
        appliedHighlightCount = 0
        installedLength = 0
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        foldedTitle.stringValue = String(localized: "suite.codeText.largeDocument", defaultValue: "Large Document")
        foldedMessage.stringValue = String(
            localized: "suite.codeText.thisDocumentIsIts",
            defaultValue: "This document is \(size). It's folded to keep things responsive.")
        showAllButton.title = String(localized: "suite.codeText.showAll", defaultValue: "Show All (\(size))")
        foldedView.isHidden = false
        scrollView.isHidden = true
    }

    private func render() {
        highlightTask?.cancel()
        isFolded = false
        foldedView.isHidden = true
        scrollView.isHidden = false
        renderCount += 1

        let text = content.text
        let length = (text as NSString).length
        let highlights = content.highlights
        guard length <= progressiveThreshold else { return renderProgressively(text, highlights: highlights) }
        // Highlights are expected in location order, so the ones in the first screenfuls are a prefix found by
        // binary search (no O(n) pass on the main thread). Unsorted input still gets fully colored, just
        // not necessarily the first screen first.
        let initialCount = Self.partitionIndex(highlights, before: initialHighlightLength)
        textView.pendingText = nil

        // Not yet attached to a layout manager: attribute edits here trigger no layout.
        let attributed = NSMutableAttributedString(string: text, attributes: baseAttributes)
        appliedHighlightCount = addHighlights(highlights[..<initialCount], to: attributed, length: length)
        textView.textStorage?.setAttributedString(attributed)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        installedLength = length

        guard initialCount < highlights.count else {
            highlightTask = nil
            return
        }
        let batchSize = max(highlightBatchSize, 1)
        highlightTask = Task { [weak self] in
            var start = initialCount
            while start < highlights.count {
                await Task.yield()  // one batch per main-queue turn: events are handled in between
                guard let self, !Task.isCancelled, let storage = self.textView.textStorage else { return }
                let end = min(start + batchSize, highlights.count)
                storage.beginEditing()
                self.appliedHighlightCount += self.addHighlights(highlights[start..<end], to: storage, length: length)
                storage.endEditing()
                start = end
            }
        }
    }

    /// Installs a large text a piece at a time, each with its highlights, one piece per main-queue turn: the first
    /// screenful shows at once and the window keeps answering while the rest arrives. Pieces end at a line break
    /// near `progressiveChunkLength` (or at a character boundary inside a very long line).
    private func renderProgressively(_ text: String, highlights: [CodeHighlight]) {
        let string = text as NSString
        let pieces = Self.pieces(of: string, length: progressiveChunkLength)
        let base = baseAttributes
        textView.textStorage?.setAttributedString(NSAttributedString())
        appliedHighlightCount = 0
        installedLength = 0
        // Until the last piece is in, a copy reaching the end of what's shown copies through to the end of the text.
        textView.pendingText = string
        guard let first = pieces.first else { return }
        install(first, of: string, highlights: highlights, attributes: base)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        highlightTask = Task { [weak self] in
            for piece in pieces.dropFirst() {
                await Task.yield()  // one piece per main-queue turn: events are handled in between
                guard let self, !Task.isCancelled else { return }
                self.install(piece, of: string, highlights: highlights, attributes: base)
            }
            self?.textView.pendingText = nil
        }
    }

    /// Appends one piece of a large text with its highlights.
    private func install(
        _ piece: NSRange, of string: NSString, highlights: [CodeHighlight], attributes: [NSAttributedString.Key: Any]
    ) {
        let attributed = NSMutableAttributedString(string: string.substring(with: piece), attributes: attributes)
        let first = Self.partitionIndex(highlights, before: piece.location)
        var index = first
        // Highlights are in location order; one may start in an earlier piece and reach into this one.
        if index > 0, NSMaxRange(highlights[index - 1].range) > piece.location { index -= 1 }
        var shifted: [CodeHighlight] = []
        while index < highlights.count, highlights[index].range.location < NSMaxRange(piece) {
            let clipped = NSIntersectionRange(highlights[index].range, piece)
            if clipped.length > 0 {
                shifted.append(
                    CodeHighlight(
                        range: NSRange(location: clipped.location - piece.location, length: clipped.length),
                        style: highlights[index].style))
            }
            index += 1
        }
        appliedHighlightCount += addHighlights(shifted[...], to: attributed, length: piece.length)
        textView.textStorage?.append(attributed)
        installedLength = NSMaxRange(piece)
    }

    /// `string` cut into pieces of about `length` UTF-16 units, each ending at the line break after the cut. A line is
    /// never split, however long: TextKit lays out a paragraph whole, so appending a long line in parts re-laid out
    /// the growing paragraph each time (a 10 MB value took ~40 s in 40 parts; whole, under a second).
    static func pieces(of string: NSString, length: Int) -> [NSRange] {
        var pieces: [NSRange] = []
        var start = 0
        let total = string.length
        let size = max(length, 1)
        while start < total {
            var end = min(start + size, total)
            if end < total { end = NSMaxRange(string.lineRange(for: NSRange(location: end - 1, length: 0))) }
            pieces.append(NSRange(location: start, length: end - start))
            start = end
        }
        return pieces
    }

    /// Index of the first highlight starting at or after `location`, assuming location order.
    static func partitionIndex(_ highlights: [CodeHighlight], before location: Int) -> Int {
        var low = 0
        var high = highlights.count
        while low < high {
            let mid = (low + high) / 2
            if highlights[mid].range.location < location { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Colors the valid highlights (in bounds, non-empty; the app's ranges are not trusted) and counts them.
    private func addHighlights(
        _ batch: ArraySlice<CodeHighlight>, to string: NSMutableAttributedString, length: Int
    ) -> Int {
        var applied = 0
        for highlight in batch {
            let range = highlight.range
            guard range.location >= 0, range.length > 0, range.location <= length - range.length else { continue }
            string.addAttribute(.foregroundColor, value: color(for: highlight.style), range: range)
            applied += 1
        }
        return applied
    }

    /// Waits until every pending highlight batch has been applied (or cancelled).
    public func waitForHighlighting() async {
        await highlightTask?.value
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: Typography.dataNSFont(dataFontSize), .foregroundColor: NSColor.labelColor]
    }

    /// The color for a token style. Palette colors are dynamic, so light/dark switch without re-highlighting.
    func color(for style: CodeTokenStyle) -> NSColor {
        if let cached = colorCache[style] { return cached }
        let color: NSColor =
            switch style {
            case .key: .labelColor
            case .punctuation: .secondaryLabelColor
            case .value(let kind): ValueTypePalette.nsColor(for: kind)
            }
        colorCache[style] = color
        return color
    }

    private func applyFont() {
        let font = Typography.dataNSFont(dataFontSize)
        textView.font = font
        textView.typingAttributes = baseAttributes
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
        }
    }

    private func applyWrapping() {
        guard let container = textView.textContainer else { return }
        let unbounded = CGFloat.greatestFiniteMagnitude
        if wrapsLines {
            container.widthTracksTextView = true
            container.size = NSSize(width: scrollView.contentSize.width, height: unbounded)
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.frame.size.width = scrollView.contentSize.width
            scrollView.hasHorizontalScroller = false
        } else {
            container.widthTracksTextView = false
            container.size = NSSize(width: unbounded, height: unbounded)
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = []
            scrollView.hasHorizontalScroller = true
        }
    }
}

/// NSTextView whose Copy writes plain text to an injectable pasteboard (so tests don't touch the user's).
public final class CodeNSTextView: NSTextView {
    public var pasteboard = NSPasteboard.general
    /// The whole text while a large one is still being installed; nil once it's all in.
    var pendingText: NSString?

    public override func copy(_ sender: Any?) {
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        guard !ranges.isEmpty else { return }
        let shown = string as NSString
        // What's shown is the start of the whole text: a selection up to its end (Select All, say) means the rest too,
        // and copies are exact, never a part that happened to be installed.
        let source = pendingText ?? shown
        let copied = ranges.map { range -> String in
            let reachesEnd = pendingText != nil && NSMaxRange(range) == shown.length
            return source.substring(
                with: reachesEnd ? NSRange(location: range.location, length: source.length - range.location) : range)
        }
        pasteboard.clearContents()
        pasteboard.setString(copied.joined(separator: "\n"), forType: .string)
    }
}
