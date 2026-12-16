import AppKit
import SnapshotTesting
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteUI

/// A tiny JSON scanner for the tests (the app supplies its own, built on its EJSON writer).
private func highlights(for text: String) -> [CodeHighlight] {
    let chars = Array(text.utf16)
    var result: [CodeHighlight] = []
    func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 10 || c == 9 || c == 13 }
    func isWordChar(_ c: UInt16) -> Bool { (48...57).contains(c) || (97...122).contains(c) || c == 45 || c == 46 }
    var i = 0
    while i < chars.count {
        let c = chars[i]
        let start = i
        if c == 34 {  // "
            i += 1
            while i < chars.count, chars[i] != 34 { i += 1 }
            i += 1
            var next = i
            while next < chars.count, isSpace(chars[next]) { next += 1 }
            let isKey = next < chars.count && chars[next] == 58
            let style: CodeTokenStyle = isKey ? .key : .value(.string)
            result.append(CodeHighlight(range: NSRange(location: start, length: i - start), style: style))
        } else if "{}[],:".utf16.contains(c) {
            i += 1
            result.append(CodeHighlight(range: NSRange(location: start, length: 1), style: .punctuation))
        } else if isWordChar(c) {
            while i < chars.count, isWordChar(chars[i]) { i += 1 }
            let word = String(utf16CodeUnits: Array(chars[start..<i]), count: i - start)
            let kind: ValueKind = word == "null" ? .null : (word == "true" || word == "false") ? .boolean : .number
            result.append(CodeHighlight(range: NSRange(location: start, length: i - start), style: .value(kind)))
        } else {
            i += 1
        }
    }
    return result
}

private let sampleJSON = """
    {
      "_id": { "$oid": "65a1f0c2e4b0a1b2c3d4e5f6" },
      "name": "Ada Lovelace",
      "age": 36,
      "active": true,
      "deletedAt": null,
      "tags": ["math", "poetry"],
      "address": { "city": "London", "geo": { "lat": 51.5072, "lng": -0.1276 } }
    }
    """

private func sampleContent(revision: Int = 1, text: String = sampleJSON, identity: String? = nil) -> CodeTextContent {
    CodeTextContent(revision: revision, text: text, highlights: highlights(for: text), identity: identity)
}

@MainActor
private func makeController(_ content: CodeTextContent = sampleContent()) -> CodeTextController {
    let controller = CodeTextController()
    controller.apply(content)
    controller.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    controller.view.layoutSubtreeIfNeeded()
    return controller
}

/// Resolves a (dynamic) color in an appearance so colors can be compared.
@MainActor
private func resolved(_ color: Any?, _ appearance: NSAppearance.Name = .aqua) -> NSColor? {
    var result: NSColor?
    NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
        result = (color as? NSColor)?.usingColorSpace(.sRGB)
    }
    return result
}

@MainActor
private func color(_ controller: CodeTextController, at location: Int) -> NSColor? {
    resolved(controller.textView.textStorage?.attribute(.foregroundColor, at: location, effectiveRange: nil))
}

@MainActor
@Test("shows the text read-only and selectable, with the find bar and a monospaced font", .spec("DOC-03"))
func codeTextBasics() {
    let controller = makeController()
    let textView = controller.textView
    #expect(textView.string == sampleJSON)
    #expect(!textView.isEditable && textView.isSelectable)
    #expect(textView.usesFindBar && textView.isIncrementalSearchingEnabled)
    #expect(textView.textLayoutManager != nil)  // TextKit 2: lays out only what's visible
    #expect(!textView.isAutomaticQuoteSubstitutionEnabled && !textView.isAutomaticLinkDetectionEnabled)
    #expect(textView.font?.isFixedPitch == true)
    #expect(textView.accessibilityLabel() == "Code")
    #expect(!controller.isFolded)
    #expect(controller.renderCount == 1)
    controller.apply(sampleContent())  // same revision
    #expect(controller.renderCount == 1)
    controller.apply(sampleContent(revision: 2, text: "{}"))
    #expect(controller.renderCount == 2)
    #expect(textView.string == "{}")
}

@MainActor
@Test("highlights color exactly their ranges with palette colors", .spec("DOC-03"))
func highlightRanges() throws {
    let controller = makeController()
    let text = sampleJSON as NSString
    let name = text.range(of: "\"Ada Lovelace\"")
    let age = text.range(of: "36")
    let key = text.range(of: "\"name\"")
    let brace = text.range(of: "{")
    #expect(color(controller, at: name.location) == resolved(ValueTypePalette.nsColor(for: .string)))
    #expect(color(controller, at: NSMaxRange(name) - 1) == resolved(ValueTypePalette.nsColor(for: .string)))
    #expect(color(controller, at: age.location) == resolved(ValueTypePalette.nsColor(for: .number)))
    #expect(color(controller, at: key.location) == resolved(NSColor.labelColor))
    #expect(color(controller, at: brace.location) == resolved(NSColor.secondaryLabelColor))
    #expect(color(controller, at: text.range(of: "true").location) == resolved(ValueTypePalette.nsColor(for: .boolean)))
    #expect(color(controller, at: text.range(of: "null").location) == resolved(ValueTypePalette.nsColor(for: .null)))
    // Whitespace between tokens keeps the base color.
    #expect(color(controller, at: NSMaxRange(key) + 1) == resolved(NSColor.labelColor))
    // Palette colors are dynamic: the same attribute resolves differently in dark mode.
    let attribute = controller.textView.textStorage?.attribute(.foregroundColor, at: name.location, effectiveRange: nil)
    #expect(resolved(attribute, .darkAqua) == resolved(ValueTypePalette.nsColor(for: .string), .darkAqua))
    #expect(resolved(attribute, .darkAqua) != resolved(attribute, .aqua))
}

@MainActor
@Test("out-of-bounds and empty ranges are ignored; unsorted highlights still apply")
func untrustedHighlights() {
    let text = "abc def"
    let controller = makeController(
        CodeTextContent(
            revision: 1, text: text,
            highlights: [
                CodeHighlight(range: NSRange(location: 4, length: 3), style: .value(.number)),
                CodeHighlight(range: NSRange(location: 0, length: 3), style: .value(.string)),
                CodeHighlight(range: NSRange(location: 5, length: 50), style: .value(.date)),
                CodeHighlight(range: NSRange(location: 1, length: 0), style: .value(.date)),
                CodeHighlight(range: NSRange(location: -1, length: 2), style: .value(.date)),
            ]))
    #expect(controller.appliedHighlightCount == 2)
    #expect(color(controller, at: 0) == resolved(ValueTypePalette.nsColor(for: .string)))
    #expect(color(controller, at: 4) == resolved(ValueTypePalette.nsColor(for: .number)))
}

@MainActor
@Test("a large text installs at once and highlights the rest in batches without blocking", .spec("DOC-03"))
func largeTextBatches() async {
    // ≈ 1.4 MB of JSON, ~150k tokens.
    let line = #"{ "index": 123456, "name": "Some fairly long string value", "ok": true, "none": null },"#
    let text = "[\n" + Array(repeating: "  " + line, count: 16_000).joined(separator: "\n") + "\n]"
    let tokens = highlights(for: text)
    #expect(tokens.count > 150_000)
    let controller = CodeTextController()
    controller.foldThreshold = nil
    controller.progressiveThreshold = .max  // this test is about batched highlighting of a text installed at once
    let clock = ContinuousClock()
    let installTime = clock.measure {
        controller.apply(CodeTextContent(revision: 1, text: text, highlights: tokens))
    }
    // Only the first 64K characters' tokens are applied synchronously.
    #expect(controller.appliedHighlightCount < tokens.count / 10)
    #expect(controller.appliedHighlightCount > 0)
    #expect(installTime < .seconds(1))
    await controller.waitForHighlighting()
    #expect(controller.appliedHighlightCount == tokens.count)
    let last = (text as NSString).range(of: "null", options: .backwards)
    #expect(color(controller, at: last.location) == resolved(ValueTypePalette.nsColor(for: .null)))
}

@MainActor
@Test("new content cancels pending highlight batches")
func cancelBatches() async {
    let text = String(repeating: "1 ", count: 40_000)
    let tokens = (0..<40_000).map { CodeHighlight(range: NSRange(location: $0 * 2, length: 1), style: .value(.number)) }
    let controller = CodeTextController()
    controller.initialHighlightLength = 10
    controller.highlightBatchSize = 1_000
    controller.apply(CodeTextContent(revision: 1, text: text, highlights: tokens))
    #expect(controller.appliedHighlightCount == 5)
    controller.apply(CodeTextContent(revision: 2, text: "x"))
    await controller.waitForHighlighting()
    #expect(controller.appliedHighlightCount == 0)
    #expect(controller.textView.string == "x")
}

@MainActor
@Test("texts over the threshold start folded with a Show All button", .spec("DOC-03"))
func foldedPlaceholder() async {
    let text = String(repeating: "x", count: 1_200_000)
    let controller = makeController(CodeTextContent(revision: 1, text: text, identity: "doc-1"))
    #expect(controller.isFolded)
    #expect(controller.textView.string.isEmpty)
    #expect(controller.scrollView.isHidden && !controller.foldedView.isHidden)
    let size = ByteCountFormatter.string(fromByteCount: 1_200_000, countStyle: .file)
    #expect(controller.showAllButton.title == "Show All (\(size))")
    #expect(controller.foldedTitle.stringValue == "Large Document")
    #expect(controller.foldedMessage.stringValue.contains(size))
    #expect(controller.renderCount == 0)

    controller.showAllButton.performClick(nil)
    #expect(!controller.isFolded)
    await controller.waitForHighlighting()  // a text this long arrives a piece at a time
    #expect((controller.textView.string as NSString).length == 1_200_000)
    #expect(!controller.scrollView.isHidden && controller.foldedView.isHidden)
    controller.showAll()  // already showing: no-op
    #expect(controller.renderCount == 1)

    // Same identity (e.g. relaxed ↔ canonical of the same document): stays unfolded.
    controller.apply(CodeTextContent(revision: 2, text: text + "y", identity: "doc-1"))
    #expect(!controller.isFolded)
    // A different document folds again, and so does content without an identity.
    controller.apply(CodeTextContent(revision: 3, text: text, identity: "doc-2"))
    #expect(controller.isFolded)
    controller.showAll()
    controller.apply(CodeTextContent(revision: 4, text: text))
    #expect(controller.isFolded)
    controller.showAll()
    controller.apply(CodeTextContent(revision: 5, text: text))
    #expect(controller.isFolded)
    // No threshold: never folds.
    controller.foldThreshold = nil
    controller.apply(CodeTextContent(revision: 6, text: text))
    #expect(!controller.isFolded)
}

@MainActor
@Test("copy writes the selected text to the pasteboard", .spec("DOC-06"))
func codeCopy() {
    let controller = makeController()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison-test-\(UUID().uuidString)"))
    controller.pasteboard = pasteboard
    #expect(controller.pasteboard === pasteboard)
    pasteboard.clearContents()
    controller.textView.copy(nil)  // empty selection: nothing copied
    #expect(pasteboard.string(forType: .string) == nil)
    let range = (sampleJSON as NSString).range(of: "\"Ada Lovelace\"")
    controller.textView.setSelectedRange(range)
    controller.textView.copy(nil)
    #expect(pasteboard.string(forType: .string) == "\"Ada Lovelace\"")
    controller.textView.selectedRanges = [NSValue(range: NSRange(location: 0, length: 1)), NSValue(range: range)]
    controller.textView.copy(nil)
    #expect(pasteboard.string(forType: .string) == "{\n\"Ada Lovelace\"")
}

@MainActor
@Test("line wrapping toggles the container width and horizontal scrolling")
func wrapping() throws {
    let controller = makeController()
    let container = try #require(controller.textView.textContainer)
    #expect(container.widthTracksTextView)
    #expect(!controller.scrollView.hasHorizontalScroller)
    controller.wrapsLines = false
    #expect(!container.widthTracksTextView)
    #expect(controller.textView.isHorizontallyResizable)
    #expect(controller.scrollView.hasHorizontalScroller)
    controller.wrapsLines = false  // unchanged: no-op
    controller.wrapsLines = true
    #expect(container.widthTracksTextView)
}

@MainActor
@Test("changing the data font size re-fonts the whole text")
func codeFontSize() {
    let controller = makeController()
    controller.dataFontSize = DataFontSize(18)
    let font = controller.textView.textStorage?.attribute(.font, at: 10, effectiveRange: nil) as? NSFont
    #expect(font?.pointSize == 18)
    controller.dataFontSize = DataFontSize(18)
    controller.apply(sampleContent(revision: 2, text: ""))
    controller.dataFontSize = DataFontSize(14)  // empty text: nothing to re-font
    #expect(controller.textView.font?.pointSize == 14)
}

@MainActor
@Test(
    "the SwiftUI wrapper renders highlighted code", .tags(.snapshot), .spec("DOC-03"),
    arguments: SnapshotAppearance.allCases)
func codeSnapshot(appearance: SnapshotAppearance) {
    let view = CodeTextView(content: sampleContent(), accessibilityLabel: "Document JSON")
    assertHostedSnapshot(
        of: view, size: CGSize(width: 560, height: 240), appearance: appearance, as: .image(perceptualPrecision: 0.98),
        named: appearance.rawValue)
}

@MainActor
@Test("the folded placeholder", .tags(.snapshot), .spec("DOC-03"), arguments: SnapshotAppearance.allCases)
func foldedSnapshot(appearance: SnapshotAppearance) {
    let view = CodeTextView(
        content: CodeTextContent(revision: 1, text: String(repeating: "x", count: 2_000_000)))
    assertHostedSnapshot(
        of: view, size: CGSize(width: 560, height: 240), appearance: appearance, as: .image(perceptualPrecision: 0.98),
        named: appearance.rawValue)
}

@Test("a large text is cut into pieces at line breaks, or at a character boundary in a very long line")
func progressivePieces() {
    let lines = NSString(string: "aaaa\nbbbb\ncccc\n")
    #expect(
        CodeTextController.pieces(of: lines, length: 3) == [
            NSRange(location: 0, length: 5), NSRange(location: 5, length: 5), NSRange(location: 10, length: 5),
        ])
    // A line is never split, however long (QA re-check of F-M5-7: appending a 10 MB line in parts re-laid out the
    // growing paragraph each time): the rest of the text still comes in pieces.
    let long = NSString(string: "ab😀cdefgh\nij\nkl")
    let pieces = CodeTextController.pieces(of: long, length: 3)
    #expect(
        pieces == [
            NSRange(location: 0, length: 11), NSRange(location: 11, length: 3), NSRange(location: 14, length: 2),
        ])
    #expect(pieces.map(\.length).reduce(0, +) == long.length)
    #expect(zip(pieces, pieces.dropFirst()).allSatisfy { NSMaxRange($0) == $1.location })
    #expect(CodeTextController.pieces(of: NSString(string: ""), length: 3).isEmpty)
}

@MainActor
@Test("a large text arrives a piece per turn: the first at once, then all of it, colored across the cuts")
func progressiveInstall() async {
    // QA F-M5-7: installing 10 MB at once kept the main thread busy for seconds.
    let text = (0..<40).map { "{\"key\($0)\": \"value \($0)\", \"n\": \($0)}" }.joined(separator: "\n")
    let content = sampleContent(text: text)
    let controller = CodeTextController()
    controller.progressiveThreshold = 100
    controller.progressiveChunkLength = 64
    controller.apply(content)
    let length = (text as NSString).length
    #expect(controller.installedLength > 0 && controller.installedLength < length)
    await controller.waitForHighlighting()
    #expect(controller.installedLength == length)
    #expect(controller.textView.string == text)
    #expect(controller.appliedHighlightCount >= content.highlights.count)
    // Every highlight is colored, wherever the cuts fell.
    for highlight in content.highlights where highlight.range.length > 0 {
        #expect(color(controller, at: highlight.range.location) == resolved(controller.color(for: highlight.style)))
    }
}

@MainActor
@Test("while a large text arrives, Select All and Copy copy all of it; a view that goes stops installing")
func copyWhileInstalling() async {
    // QA review Rm2: ⌘A ⌘C during the install copied only the pieces in so far.
    let text = (0..<40).map { "{\"key\($0)\": \"value \($0)\"}" }.joined(separator: "\n")
    let controller = CodeTextController()
    controller.progressiveThreshold = 100
    controller.progressiveChunkLength = 64
    controller.textView.pasteboard = NSPasteboard.withUniqueName()
    controller.apply(sampleContent(text: text))
    let length = (text as NSString).length
    #expect(controller.installedLength < length)
    controller.textView.selectAll(nil)
    controller.textView.copy(nil)
    #expect(controller.textView.pasteboard.string(forType: .string) == text)
    // A selection inside what's shown copies just that.
    controller.textView.setSelectedRange(NSRange(location: 0, length: 5))
    controller.textView.copy(nil)
    #expect(controller.textView.pasteboard.string(forType: .string) == String(text.prefix(5)))

    controller.stopRendering()
    await controller.waitForHighlighting()
    #expect(controller.installedLength < length)  // stopped where it was
    controller.textView.selectAll(nil)
    controller.textView.copy(nil)
    #expect(controller.textView.pasteboard.string(forType: .string)?.count == controller.installedLength)
}
