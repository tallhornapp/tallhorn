import AppKit
import SnapshotTesting
import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@testable import SuiteUI

/// An in-memory tree that records every request, so tests can assert what the outline asked for.
private final class FakeTreeSource: OutlineTreeSource {
    struct Entry {
        var node: TreeNode
        var children: [Entry] = []
        /// Lets a node claim many children without storing them (generated on request).
        var generatedChildCount = 0
    }

    var revision: Int
    var roots: [Entry]
    private(set) var requests: [(path: TreePath, range: Range<Int>)] = []
    var shortChunks = false

    init(revision: Int = 1, roots: [Entry]) {
        self.revision = revision
        self.roots = roots
    }

    private func entry(at path: TreePath) -> Entry? {
        var level = roots
        var found: Entry?
        for id in path.components {
            guard let next = level.first(where: { $0.node.id == id }) else { return nil }
            found = next
            level = next.children
        }
        return found
    }

    func numberOfChildren(of path: TreePath) -> Int {
        guard !path.isRoot else { return roots.count }
        guard let entry = entry(at: path) else { return 0 }
        return entry.generatedChildCount > 0 ? entry.generatedChildCount : entry.children.count
    }

    func children(of path: TreePath, in range: Range<Int>) -> [TreeNode] {
        requests.append((path, range))
        if path.isRoot { return roots[range].map(\.node) }
        guard let entry = entry(at: path) else { return [] }
        if entry.generatedChildCount > 0 {
            let effective = shortChunks ? range.prefix(range.count / 2) : range[...]
            return effective.map {
                TreeNode(id: "\($0)", key: "[\($0)]", value: "\($0)", kind: .number, typeName: "Int32")
            }
        }
        return entry.children[range].map(\.node)
    }
}

private func leaf(_ id: String, _ value: String, _ kind: ValueKind = .string, _ type: String = "String")
    -> FakeTreeSource.Entry
{
    .init(node: TreeNode(id: id, value: value, kind: kind, typeName: type))
}

private func container(_ id: String, _ children: [FakeTreeSource.Entry], array: Bool = false) -> FakeTreeSource.Entry {
    .init(
        node: TreeNode(
            id: id, value: array ? "[ \(children.count) items ]" : "{ \(children.count) fields }",
            kind: array ? .array : .object, typeName: array ? "Array" : "Object", isExpandable: true),
        children: children)
}

private func bigArray(_ id: String, count: Int) -> FakeTreeSource.Entry {
    .init(
        node: TreeNode(
            id: id, value: "[ \(count) items ]", kind: .array, typeName: "Array", isExpandable: true),
        generatedChildCount: count)
}

private func sampleSource(revision: Int = 1) -> FakeTreeSource {
    FakeTreeSource(
        revision: revision,
        roots: [
            leaf("_id", "ObjectId('65a1f0c2e4b0a1b2c3d4e5f6')", .identifier, "ObjectId"),
            leaf("name", "Ada Lovelace"),
            leaf("age", "36", .number, "Int32"),
            container(
                "address",
                [
                    leaf("city", "London"),
                    container(
                        "geo", [leaf("lat", "51.5072", .number, "Double"), leaf("lng", "-0.1276", .number, "Double")]),
                ]),
            container("tags", [leaf("0", "math"), leaf("1", "poetry")], array: true),
            leaf("active", "true", .boolean, "Boolean"),
            leaf("deletedAt", "null", .null, "Null"),
        ])
}

@MainActor
private func makeController(_ source: FakeTreeSource = sampleSource(), chunkSize: Int = 500) -> OutlineTreeController {
    let controller = OutlineTreeController()
    controller.chunkSize = chunkSize
    controller.apply(source: source)
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
    controller.view.layoutSubtreeIfNeeded()
    return controller
}

@MainActor
private func item(_ controller: OutlineTreeController, _ components: String...) -> OutlineTreeItem? {
    let path = TreePath(components)
    for row in 0..<controller.outlineView.numberOfRows {
        if let item = controller.outlineView.item(atRow: row) as? OutlineTreeItem, item.path == path, !item.isShowMore {
            return item
        }
    }
    return nil
}

@MainActor
private func expand(_ controller: OutlineTreeController, _ components: String...) {
    let path = TreePath(components)
    let row = (0..<controller.outlineView.numberOfRows).first {
        (controller.outlineView.item(atRow: $0) as? OutlineTreeItem)?.path == path
    }
    if let row { controller.outlineView.expandItem(controller.outlineView.item(atRow: row)) }
}

@MainActor
private func cellText(_ controller: OutlineTreeController, row: Int, column: Int) -> NSTableCellView? {
    controller.outlineView(
        controller.outlineView, viewFor: controller.outlineView.tableColumns[column],
        item: controller.outlineView.item(atRow: row) as Any) as? NSTableCellView
}

// MARK: Model types

@Test("tree paths append ids and describe themselves")
func treePaths() {
    let path = TreePath.root.appending("address").appending("city")
    #expect(path.components == ["address", "city"])
    #expect(path.depth == 2)
    #expect(!path.isRoot && TreePath.root.isRoot)
    #expect(path.description == "address › city")
}

@Test("values are cut at 256 characters with an ellipsis; keys default to ids", .spec("DOC-08"))
func nodeTruncation() {
    let long = TreeNode(id: "k", value: String(repeating: "é", count: 10_000), kind: .string, typeName: "String")
    #expect(long.value.count == TreeNode.maxDisplayLength)
    #expect(long.value.hasSuffix("…"))
    #expect(long.key == "k")
    // 200 two-byte characters: more than 256 UTF-8 bytes but short enough to keep.
    let short = TreeNode(id: "k", value: String(repeating: "é", count: 200), kind: .string, typeName: "String")
    #expect(short.value.count == 200)
    #expect(short.accessibilityLabel == "k: \(short.value), String")
}

// MARK: Loading

@MainActor
@Test("top-level rows load on apply; children only when their parent expands", .spec("DOC-02"))
func lazyChildren() {
    let source = sampleSource()
    let controller = makeController(source)
    #expect(controller.outlineView.numberOfRows == 7)
    #expect(controller.materializedNodeCount == 7)
    #expect(source.requests.map(\.path) == [.root])
    #expect(controller.outlineView.tableColumns.map(\.title) == ["Key", "Value", "Type"])
    #expect(controller.outlineView.isExpandable(item(controller, "address")))
    #expect(!controller.outlineView.isExpandable(item(controller, "name")))
    expand(controller, "address")
    #expect(controller.outlineView.numberOfRows == 9)
    #expect(source.requests.last?.path == TreePath(["address"]))
    #expect(controller.materializedNodeCount == 9)
    // A leaf never asks the source for children.
    #expect(controller.outlineView(controller.outlineView, numberOfChildrenOfItem: item(controller, "name")) == 0)
}

@MainActor
@Test("expanding a node with 50,000 children builds only the first chunk", .spec("DOC-02"))
func fiftyThousandChildren() {
    let source = FakeTreeSource(roots: [bigArray("items", count: 50_000)])
    let controller = makeController(source)
    expand(controller, "items")
    #expect(source.requests.last?.range == 0..<500)
    #expect(controller.materializedNodeCount == 1 + 500)
    #expect(controller.outlineView.numberOfRows == 1 + 500 + 1)  // + "Show 500 More"
    let last = controller.outlineView.item(atRow: 501) as? OutlineTreeItem
    #expect(last?.isShowMore == true)
}

@MainActor
@Test("\"Show More\" loads the next chunk and disappears when everything is loaded", .spec("DOC-02"))
func showMoreChunks() throws {
    let source = FakeTreeSource(roots: [bigArray("items", count: 1_200)])
    let controller = makeController(source)
    expand(controller, "items")
    let showMore = try #require(controller.outlineView.item(atRow: 501) as? OutlineTreeItem)
    #expect(controller.showMoreTitle(for: showMore) == "Show 500 More")
    #expect(controller.showMoreDetail(for: showMore) == "Showing 500 of \(1_200.formatted())")
    controller.select(TreePath(["items", "499"]))
    controller.outlineView.selectRowIndexes([501], byExtendingSelection: false)
    #expect(controller.selectedPath == nil)  // the "Show More" row is not a node
    controller.activate(row: 501)
    #expect(source.requests.last?.range == 500..<1_000)
    #expect(controller.outlineView.numberOfRows == 1 + 1_000 + 1)
    #expect(controller.selectedPath == TreePath(["items", "500"]))  // selection moves to the first new row
    #expect(controller.showMoreTitle(for: showMore) == "Show 200 More")
    controller.showMore(for: showMore)
    #expect(source.requests.last?.range == 1_000..<1_200)
    #expect(controller.outlineView.numberOfRows == 1 + 1_200)
    #expect((controller.outlineView.item(atRow: 1_200) as? OutlineTreeItem)?.path == TreePath(["items", "1199"]))
    controller.showMore(for: try #require(item(controller, "items")))  // not a "Show More" row: ignored
    #expect(controller.outlineView.numberOfRows == 1 + 1_200)
}

@MainActor
@Test("the Show More button and its value cell describe the remaining rows", .spec("DOC-02"))
func showMoreCells() throws {
    let source = FakeTreeSource(roots: [bigArray("items", count: 600)])
    let controller = makeController(source)
    expand(controller, "items")
    let keyCell = try #require(cellText(controller, row: 501, column: 0))
    let button = try #require(keyCell.subviews.compactMap { $0 as? NSButton }.first)
    #expect(button.title == "Show 100 More")
    #expect(cellText(controller, row: 501, column: 1)?.textField?.stringValue == "Showing 500 of 600")
    #expect(cellText(controller, row: 501, column: 2) == nil)
    let rowView = controller.outlineView(
        controller.outlineView, rowViewForItem: controller.outlineView.item(atRow: 501)!)
    #expect(rowView?.accessibilityLabel() == "Show 100 More")
    controller.outlineView.scrollRowToVisible(501)
    let liveCell = try #require(controller.outlineView.view(atColumn: 0, row: 501, makeIfNecessary: true))
    controller.showMoreClicked(try #require(liveCell.subviews.compactMap { $0 as? NSButton }.first))
    #expect(controller.outlineView.numberOfRows == 601)
}

@MainActor
@Test("a source that returns fewer nodes than it promised doesn't leave an endless Show More")
func shortSource() {
    let source = FakeTreeSource(roots: [bigArray("items", count: 50_000)])
    source.shortChunks = true
    let controller = makeController(source)
    expand(controller, "items")
    #expect(controller.outlineView.numberOfRows == 1 + 250)
}

// MARK: Revisions

@MainActor
@Test("an unchanged revision doesn't reload; a new one keeps expansion, loaded chunks and selection")
func revisionPreservesState() throws {
    let source = FakeTreeSource(roots: sampleSource().roots + [bigArray("items", count: 2_000)])
    let controller = makeController(source)
    expand(controller, "address")
    expand(controller, "address", "geo")
    expand(controller, "items")
    controller.showMore(for: try #require(controller.outlineView.item(atRow: 12 + 500) as? OutlineTreeItem))
    controller.select(TreePath(["address", "geo", "lat"]))
    var reported: [TreePath?] = []
    controller.onSelectionChange = { reported.append($0) }

    controller.apply(source: source)
    #expect(controller.reloadCount == 1)

    // New revision: "address.geo" survives, "tags" is gone, "items" still has 1,000 rows loaded.
    source.revision = 2
    source.roots.removeAll { $0.node.id == "tags" }
    controller.apply(source: source)
    #expect(controller.reloadCount == 2)
    #expect(controller.outlineView.isItemExpanded(item(controller, "address")))
    #expect(controller.outlineView.isItemExpanded(item(controller, "address", "geo")))
    #expect(controller.outlineView.isItemExpanded(item(controller, "items")))
    #expect(item(controller, "items")?.children?.count == 1_000)
    #expect(controller.selectedPath == TreePath(["address", "geo", "lat"]))
    #expect(reported.isEmpty)  // selection kept → no echo

    // The selected node disappears: the selection change is reported.
    source.revision = 3
    source.roots.removeAll { $0.node.id == "address" }
    controller.apply(source: source)
    #expect(controller.selectedPath == nil)
    #expect(reported == [nil])

    // A different source object always reloads.
    controller.apply(source: sampleSource(revision: 3))
    #expect(controller.reloadCount == 4)
}

@MainActor
@Test("initial expansion opens new nodes up to the depth, but not ones the user collapsed")
func initialExpansion() {
    let source = sampleSource()
    let controller = OutlineTreeController()
    controller.initialExpansionDepth = 1
    controller.apply(source: source)
    #expect(controller.outlineView.isItemExpanded(item(controller, "address")))
    #expect(controller.outlineView.isItemExpanded(item(controller, "tags")))
    #expect(!controller.outlineView.isItemExpanded(item(controller, "address", "geo")))
    controller.outlineView.collapseItem(item(controller, "tags"))
    source.revision = 2
    source.roots.append(container("extra", [leaf("x", "1")]))
    controller.apply(source: source)
    #expect(!controller.outlineView.isItemExpanded(item(controller, "tags")))
    #expect(controller.outlineView.isItemExpanded(item(controller, "extra")))
}

// MARK: Expand all

@MainActor
@Test("⌥-click expand-all opens descendants but stops at the node budget", .spec("DOC-02"))
func expandAllBounded() {
    let deep = container(
        "root",
        [
            container("a", [container("b", [leaf("c", "1")])]),
            bigArray("huge", count: 50_000),
            container("z", [leaf("y", "2")]),
        ])
    let source = FakeTreeSource(roots: [deep])
    let controller = makeController(source)
    controller.expandAllNodeLimit = 400
    controller.outlineView.expandItem(item(controller, "root"), expandChildren: true)
    #expect(controller.outlineView.isItemExpanded(item(controller, "root", "a")))
    #expect(controller.outlineView.isItemExpanded(item(controller, "root", "huge")))
    // Only the first chunk of "huge" was built, and the budget stopped the walk before "z" was expanded.
    #expect(item(controller, "root", "huge")?.children?.count == 500)
    #expect(controller.materializedNodeCount == 1 + 3 + 1 + 500)
    #expect(!controller.outlineView.isItemExpanded(item(controller, "root", "z")))
}

@MainActor
@Test("expand-all respects the depth limit")
func expandAllDepth() {
    let source = FakeTreeSource(roots: [container("l0", [container("l1", [container("l2", [leaf("x", "1")])])])])
    let controller = makeController(source)
    controller.expandAllDepthLimit = 1
    controller.outlineView.expandItem(item(controller, "l0"), expandChildren: true)
    #expect(controller.outlineView.isItemExpanded(item(controller, "l0", "l1")))
    #expect(!controller.outlineView.isItemExpanded(item(controller, "l0", "l1", "l2")))
    controller.outlineView.expandItem(item(controller, "l0", "l1", "l2"), expandChildren: false)
    #expect(controller.outlineView.isItemExpanded(item(controller, "l0", "l1", "l2")))
}

// MARK: Cells & accessibility

@MainActor
@Test("cells show key, colored value and type; rows speak \"key: value, type\"", .spec("DOC-02", "UI-06"))
func cellsAndAccessibility() throws {
    let controller = makeController()
    let key = try #require(cellText(controller, row: 2, column: 0))
    let value = try #require(cellText(controller, row: 2, column: 1))
    let type = try #require(cellText(controller, row: 2, column: 2))
    #expect(key.textField?.stringValue == "age")
    #expect(value.textField?.stringValue == "36")
    #expect(value.textField?.textColor == ValueTypePalette.nsColor(for: .number))
    #expect(type.textField?.stringValue == "Int32")
    #expect(type.textField?.textColor == .secondaryLabelColor)
    // On the focused tree's selected row every column reads in the selected-text color.
    for cell in [key, value, type] { cell.backgroundStyle = .emphasized }
    #expect(
        [key, value, type].allSatisfy { $0.textField?.textColor == .alternateSelectedControlTextColor })
    value.backgroundStyle = .normal
    #expect(value.textField?.textColor == ValueTypePalette.nsColor(for: .number))
    #expect(key.accessibilityLabel() == "age: 36, Int32")
    #expect(value.accessibilityLabel() == "36")
    #expect(type.accessibilityLabel() == "Int32")
    let rowView = controller.outlineView(controller.outlineView, rowViewForItem: controller.outlineView.item(atRow: 2)!)
    #expect(rowView?.accessibilityLabel() == "age: 36, Int32")
    #expect(controller.outlineView.accessibilityLabel() == "Document Tree")
    #expect(
        controller.outlineView(controller.outlineView, viewFor: nil, item: controller.outlineView.item(atRow: 0)!)
            == nil)
    #expect(
        controller.outlineView(controller.outlineView, viewFor: controller.outlineView.tableColumns[0], item: "x")
            == nil)
}

@MainActor
@Test("changing the data font size resizes rows")
func treeFontSize() {
    let controller = makeController()
    let before = controller.outlineView.rowHeight
    controller.dataFontSize = DataFontSize(18)
    #expect(controller.outlineView.rowHeight > before)
    controller.dataFontSize = DataFontSize(18)
}

// MARK: Selection, open, copy, menu

@MainActor
@Test("selecting a path reveals it; user selection is reported; unknown paths deselect")
func treeSelection() {
    let controller = makeController()
    var reported: [TreePath?] = []
    controller.onSelectionChange = { reported.append($0) }
    controller.select(TreePath(["address", "geo", "lng"]))
    #expect(controller.selectedPath == TreePath(["address", "geo", "lng"]))
    #expect(controller.outlineView.isItemExpanded(item(controller, "address", "geo")))
    #expect(reported.isEmpty)  // programmatic selection doesn't echo
    controller.outlineView.selectRowIndexes([0], byExtendingSelection: false)
    #expect(reported == [TreePath(["_id"])])
    controller.select(TreePath(["nope", "x"]))
    #expect(controller.selectedPath == nil)
    controller.select(TreePath.root)
    #expect(controller.selectedPath == nil)
}

@MainActor
@Test("double-click or Return opens the node")
func treeOpen() {
    let controller = makeController()
    var opened: [TreePath] = []
    controller.onOpen = { opened.append($0) }
    controller.openClickedRow()  // nothing selected
    controller.select(TreePath(["name"]))
    controller.openClickedRow()
    let returnKey = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
    controller.outlineView.keyDown(with: returnKey!)
    #expect(opened == [TreePath(["name"]), TreePath(["name"])])
    let down = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125)
    controller.outlineView.keyDown(with: down!)
    #expect(controller.selectedPath == TreePath(["age"]))
}

@MainActor
@Test("copy puts the node's value (or the app's text) on the pasteboard", .spec("DOC-06"))
func treeCopy() {
    let controller = makeController()
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("bison-test-\(UUID().uuidString)"))
    controller.pasteboard = pasteboard
    let copyItem = NSMenuItem(title: "Copy", action: #selector(OutlineTreeController.copy(_:)), keyEquivalent: "c")
    #expect(!controller.validateMenuItem(copyItem))
    #expect(controller.validateMenuItem(NSMenuItem(title: "Other", action: nil, keyEquivalent: "")))
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == nil)
    controller.select(TreePath(["name"]))
    #expect(controller.validateMenuItem(copyItem))
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "Ada Lovelace")
    controller.copyText = { path in "{ \"\(path.components.last ?? "")\": … }" }
    controller.copy(nil)
    #expect(pasteboard.string(forType: .string) == "{ \"name\": … }")
}

@MainActor
@Test("the context menu comes from the app's hook for the clicked node")
func treeContextMenu() {
    let controller = makeController(FakeTreeSource(roots: [bigArray("items", count: 600)]))
    #expect(controller.menuItems(forRow: 0).isEmpty)  // no hook
    controller.contextMenuItems = { path in [NSMenuItem(title: "Copy Path \(path)", action: nil, keyEquivalent: "")] }
    #expect(controller.menuItems(forRow: 0).map(\.title) == ["Copy Path items"])
    #expect(controller.menuItems(forRow: -1).isEmpty)
    expand(controller, "items")
    #expect(controller.menuItems(forRow: 501).isEmpty)  // "Show More" row
    let menu = NSMenu()
    controller.menuNeedsUpdate(menu)  // no clicked row
    #expect(menu.items.isEmpty)
}

// MARK: SwiftUI wrapper

@MainActor
@Test("the SwiftUI wrapper renders the tree", .tags(.snapshot), .spec("DOC-02"), arguments: SnapshotAppearance.allCases)
func treeSnapshot(appearance: SnapshotAppearance) {
    var selection: TreePath? = TreePath(["address", "city"])
    let binding = Binding(get: { selection }, set: { selection = $0 })
    let roots = sampleSource().roots
    let source = FakeTreeSource(roots: [roots[0], roots[1], roots[3], bigArray("scores", count: 250)])
    let tree = OutlineTree(
        source: source, initialExpansionDepth: 1, chunkSize: 4, selection: binding,
        copyText: { _ in nil }, contextMenu: { _ in [] })
    assertHostedSnapshot(
        of: tree, size: CGSize(width: 560, height: 360), appearance: appearance, as: .image(perceptualPrecision: 0.98),
        named: appearance.rawValue)
}

@Test("a value that is one enormous Character is still cut to the display length")
func graphemeBombTruncated() {
    let bomb = "a" + String(repeating: "\u{0301}", count: 100_000)
    let node = TreeNode(id: "x", key: "k", value: bomb, kind: .string, typeName: "String", isExpandable: false)
    #expect(node.value.unicodeScalars.count == TreeNode.maxDisplayLength)
}

/// The room a key cell's label has inside the Key column, after the row's indentation and disclosure triangle and the
/// cell's own insets.
@MainActor
private func keyRoom(_ controller: OutlineTreeController, row: Int) -> CGFloat {
    let outline = controller.outlineView
    let column = outline.tableColumns[0]
    return column.width - (outline.frameOfCell(atColumn: 0, row: row).minX - outline.rect(ofColumn: 0).minX)
        - 2 * Spacing.xxs
}

@MainActor
private func keyLabelWidth(_ controller: OutlineTreeController, row: Int) throws -> CGFloat {
    let outline = controller.outlineView
    let cell = try #require(
        controller.outlineView(outline, viewFor: outline.tableColumns[0], item: outline.item(atRow: row) as Any)
            as? NSTableCellView)
    return try #require(cell.textField).intrinsicContentSize.width
}

@MainActor
@Test(
    "the Key column fits the widest key on screen, Value takes the rest, and a width the user set stays",
    .spec("DOC-02"))
func keyColumnFitsKeys() throws {
    let ids = (0..<3).map { "00000000000000000000049\($0)e" }
    let documents = FakeTreeSource(roots: ids.map { container($0, [leaf("name", "Ada")]) })
    let controller = makeController(documents)
    let key = try #require(controller.outlineView.tableColumn(withIdentifier: OutlineTreeController.keyColumn))
    let value = try #require(controller.outlineView.tableColumn(withIdentifier: OutlineTreeController.valueColumn))
    // The whole id fits after the disclosure triangle.
    #expect(try keyLabelWidth(controller, row: 0) <= keyRoom(controller, row: 0))
    #expect(key.width <= OutlineTreeController.keyWidthRange.upperBound)
    // Value fills the rest of the view, within the full-width style's own inset.
    let total =
        controller.outlineView.tableColumns.reduce(0) { $0 + $1.width }
        + CGFloat(controller.outlineView.numberOfColumns) * controller.outlineView.intercellSpacing.width
    #expect(abs(total - controller.outlineView.bounds.width) <= 8 && value.width > key.width)

    // Short keys keep the narrowest width.
    let short = makeController()
    #expect(
        short.outlineView.tableColumn(withIdentifier: OutlineTreeController.keyColumn)?.width
            == OutlineTreeController.keyWidthRange.lowerBound)

    // Once the user resizes it, new rows don't refit it.
    key.width = 300
    #expect(controller.userSizedKeyColumn)
    documents.roots = [leaf("a", "1")]
    documents.revision = 2
    controller.apply(source: documents)
    #expect(key.width == 300)
}

@MainActor
@Test("the Key column grows for an expanded node's long key, holds while its source reloads", .spec("DOC-02"))
func keyColumnGrowsWithinASource() throws {
    let deep = "a_rather_long_field_name_inside_the_document"
    let source = FakeTreeSource(roots: [container("doc", [leaf(deep, "1")])])
    let controller = makeController(source)
    let key = try #require(controller.outlineView.tableColumn(withIdentifier: OutlineTreeController.keyColumn))
    #expect(key.width == OutlineTreeController.keyWidthRange.lowerBound)
    expand(controller, "doc")
    #expect(try keyLabelWidth(controller, row: 1) <= keyRoom(controller, row: 1))
    let grown = key.width
    #expect(grown > OutlineTreeController.keyWidthRange.lowerBound)

    // The same source with shorter keys: the column stays put rather than jumping back.
    source.roots = [container("doc", [leaf("x", "1")])]
    source.revision = 2
    controller.apply(source: source)
    #expect(key.width == grown)
    // Another source fits its own keys.
    controller.apply(source: FakeTreeSource(roots: [leaf("y", "2")]))
    #expect(key.width == OutlineTreeController.keyWidthRange.lowerBound)
}
