import BSONCore
import BisonDriver
import BisonFeatures
import Foundation
import SuiteDesign
import SuiteUI

/// The page's documents as a lazy key / value / type tree (DOC-02). Nodes are decoded from BSON only when their
/// parent is expanded; paths are element keys (array indices as strings), the first component the row index.
final class DocumentTreeSource: OutlineTreeSource {
    let revision: Int
    private let documents: [BSONDocument]

    init(documents: [BSONDocument], revision: Int) {
        self.documents = documents
        self.revision = revision
    }

    func numberOfChildren(of path: TreePath) -> Int {
        if path.isRoot { return documents.count }
        switch value(at: path) {
        case .document(let document)?, .array(let document)?: return document.count
        default: return 0
        }
    }

    func children(of path: TreePath, in range: Range<Int>) -> [TreeNode] {
        if path.isRoot {
            let typeName = String(localized: "documentTree.document", defaultValue: "Document")
            return range.map { index in
                let document = documents[index]
                let id = document["_id"].map(Self.title) ?? "#\(index + 1)"
                return TreeNode(
                    id: String(index), key: id, value: DisplayFormatter.preview(.document(document)), kind: .object,
                    typeName: typeName, isExpandable: !document.isEmpty)
            }
        }
        guard let container = value(at: path) else { return [] }
        let elements: [BSONDocument.Element]
        switch container {
        case .document(let document), .array(let document): elements = Array(document)
        default: return []
        }
        return range.compactMap { index in
            guard elements.indices.contains(index) else { return nil }
            let element = elements[index]
            // Duplicate keys are legal in BSON; the index keeps ids unique while the key stays as written.
            return Self.node(element.value, id: "\(index):\(element.key)", key: DisplayFormatter.key(element.key))
        }
    }

    /// A document's row title: its `_id`, written out when it's an object or array (QA F-M5-12: "{ 2 fields }").
    static func title(_ id: BSONValue) -> String {
        switch id {
        case .document, .array:
            DisplayFormatter.truncate(DisplayFormatter.sanitized(ShellSyntax.render(id, style: .compact)), to: 120)
        default:
            DisplayFormatter.preview(id)
        }
    }

    static func node(_ value: BSONValue, id: String, key: String) -> TreeNode {
        let expandable: Bool =
            switch value {
            case .document(let d), .array(let d): !d.isEmpty
            default: false
            }
        return TreeNode(
            id: id, key: key, value: DisplayFormatter.preview(value), kind: DocumentGrid.kind(of: value),
            typeName: value.typeName, isExpandable: expandable)
    }

    /// The BSON value a tree path points to.
    func value(at path: TreePath) -> BSONValue? {
        guard let first = path.components.first, let row = Int(first), documents.indices.contains(row) else {
            return nil
        }
        var current: BSONValue = .document(documents[row])
        for component in path.components.dropFirst() {
            switch current {
            case .document(let container), .array(let container):
                guard let next = Self.child(container, component) else { return nil }
                current = next
            default:
                return nil
            }
        }
        return current
    }

    /// `index:key` ids resolve by position (exact even with duplicate keys).
    private static func child(_ container: BSONDocument, _ id: String) -> BSONValue? {
        guard let colon = id.firstIndex(of: ":"), let index = Int(id[..<colon]) else { return nil }
        var position = 0
        for element in container {
            if position == index { return element.value }
            position += 1
        }
        return nil
    }

    /// Relaxed EJSON of the node at `path` (⌘C in the tree).
    func copyText(at path: TreePath) -> String? {
        value(at: path).map { EJSONText.string($0) }
    }

    /// The path of a document's top-level field: the first element with that key, as the grid shows it.
    static func path(row: Int, field key: String, in document: BSONDocument) -> TreePath {
        let index = document.keys.firstIndex(of: key) ?? 0
        return TreePath([String(row), "\(index):\(key)"])
    }
}

/// One tree source per page. A new source object makes the outline reload (losing expansion and scroll), so the
/// view asks this on every pass and gets the same object until the page changes.
final class TreeSourceCache {
    private weak var model: DocumentsModel?
    private var source: DocumentTreeSource?
    /// Sources made so far (tests check that unchanged pages reuse theirs).
    private(set) var made = 0

    func source(for model: DocumentsModel, documents: [BSONDocument]) -> DocumentTreeSource {
        if let source, self.model === model, source.revision == model.revision { return source }
        let fresh = DocumentTreeSource(documents: documents, revision: model.revision)
        self.model = model
        source = fresh
        made += 1
        return fresh
    }
}

/// The page as Extended JSON text for the JSON view (DOC-03), with highlight ranges.
nonisolated enum DocumentJSON {
    /// - Parameters:
    ///   - revision: the content's revision; it must change with `canonical` too, or the view keeps the old text.
    ///   - page: identifies the page (the same in both modes), so a large page stays unfolded when switching
    ///     relaxed ⇄ canonical. Defaults to `revision`.
    @concurrent
    static func make(_ documents: [BSONDocument], canonical: Bool, revision: Int, page: Int? = nil) async
        -> CodeTextContent
    {
        build(documents, canonical: canonical, revision: revision, page: page)
    }

    static func build(_ documents: [BSONDocument], canonical: Bool, revision: Int, page: Int? = nil)
        -> CodeTextContent
    {
        // A field per line, the way mongosh prints documents (one long line per document was hard to read).
        let text =
            documents.isEmpty
            ? "[]"
            : "[\n"
                + documents.map { indented(EJSONText.indentedString($0, canonical: canonical)) }
                .joined(separator: ",\n") + "\n]"
        return CodeTextContent(
            revision: revision, text: text, highlights: highlights(for: text), identity: String(page ?? revision))
    }

    /// One document's lines, indented inside the page's array. JSON text breaks lines only between tokens (a newline in
    /// a string is escaped), so every line break is a "\n".
    static func indented(_ document: String) -> String {
        "  " + document.replacingOccurrences(of: "\n", with: "\n  ")
    }

    /// Tokens in document order (the view applies them in batches and relies on that order).
    static func highlights(for text: String) -> [CodeHighlight] {
        ShellLexer.tokens(in: text).compactMap { token in
            let range = NSRange(location: token.range.lowerBound, length: token.range.count)
            switch token.kind {
            case .key, .operatorKey: return CodeHighlight(range: range, style: .key)
            case .punctuation: return CodeHighlight(range: range, style: .punctuation)
            case .string: return CodeHighlight(range: range, style: .value(.string))
            case .number: return CodeHighlight(range: range, style: .value(.number))
            case .keyword: return CodeHighlight(range: range, style: .value(.boolean))
            default: return nil
            }
        }
    }
}
