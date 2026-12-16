---
name: appkit-data-views
description: Building Bison's high-performance AppKit data views and bridging them into SwiftUI — SuiteUI.DataGrid (view-based NSTableView with dynamic columns, cell reuse, paging cache, pinned columns, copy, sorting, column persistence), SuiteUI.OutlineTree (lazy NSOutlineView for huge BSON documents), SuiteEditor code editor (vendored CodeEditTextView/SourceEditor + tree-sitter), NSViewRepresentable/NSViewControllerRepresentable coordinator patterns, first responder and menu validation, and performance budgets. Use when touching the grid, tree, JSON/query editors, any NSTableView/NSOutlineView/NSTextView, or any SwiftUI↔AppKit bridge.
---

# AppKit data views in Bison

Why AppKit: SwiftUI `Table`/`List`/`OutlineGroup` have documented performance and diffing problems at Bison's scale (macOS 15.5+ scroll hangs, dynamic-column crashes). Budgets are in NFR-02/03/04: 10k rows × 50 columns at P95 < 16 ms per frame, and a 16 MB document opens in < 1 s. See `docs/ARCHITECTURE.md` §6.3–6.4 and the design rules in `macos-design` §10 of its digest.

## Bridging pattern (use for all three components)

```swift
public struct DataGrid: NSViewControllerRepresentable {
    public let source: any GridSource              // Sendable snapshot or paging facade, owned by the feature model
    @Binding public var selection: IndexSet
    public var onOpen: (Int) -> Void

    public func makeNSViewController(context: Context) -> DataGridController {
        let vc = DataGridController()
        vc.onSelectionChange = { context.coordinator.selectionChanged($0) }
        vc.onOpen = onOpen
        return vc
    }
    public func updateNSViewController(_ vc: DataGridController, context: Context) {
        context.coordinator.parent = self            // keep bindings fresh
        vc.apply(source: source)                     // MUST be cheap + idempotent: diff by source.revision, never reloadData() blindly
        if vc.selectedRows != selection { vc.select(selection) }   // avoid feedback loops
    }
    public func makeCoordinator() -> Coordinator { Coordinator(self) }
    @MainActor public final class Coordinator { var parent: DataGrid; init(_ p: DataGrid) { parent = p }
        func selectionChanged(_ s: IndexSet) { if parent.selection != s { parent.selection = s } } }
}
```

Rules:
- **`update…` runs often.** Compare a `revision` counter or identity before touching AppKit. Never call `reloadData()` unless the data actually changed. Prefer `reloadData(forRowIndexes:columnIndexes:)` or insert and remove calls.
- **Mutate bindings only when the value differs,** or you get SwiftUI update loops ("Modifying state during view update").
- The controller owns AppKit state: scroll position, column widths, first responder. The feature model owns the data and selection. **No AppKit types in feature models.**
- Size with `sizeThatFits` or `intrinsicContentSize` only where needed. Otherwise let the container size the view.
- **First responder and menus:** implement `copy(_:)`, `delete(_:)` and `selectAll(_:)` on the controller or view, plus `validateMenuItem(_:)` / `NSMenuItemValidation`, so Edit-menu items enable correctly. Expose actions to SwiftUI menus through `FocusedValue` from the hosting view.
- Everything here is `@MainActor`. Heavy work (formatting cell strings, flattening, decoding) happens before the data reaches the view, in `@concurrent` functions that return `Sendable` page snapshots.

## DataGrid (NSTableView)

- **View-based** table with `.fullWidth` style, `rowSizeStyle = .small` (or a fixed `rowHeight`), `usesAlternatingRowBackgroundColors = true`, `gridStyleMask = [.solidVerticalGridLineMask]`, `columnAutoresizingStyle = .noColumnAutoresizing`, `allowsMultipleSelection`, and `allowsColumnReordering`/`Resizing`. On 26+, wrap the scroll view in a SwiftUI host with `.scrollEdgeEffectStyle(.hard, for: .top)`.
- **Cells:**
  - Reuse via `makeView(withIdentifier:owner:)` with one identifier per cell kind (scalar, nested chip, null, binary).
  - A cell is an `NSTableCellView` with one `NSTextField` (`lineBreakMode = .byTruncatingMiddle`, `allowsExpansionToolTips = true`, `cell?.truncatesLastVisibleLine = true`), with the font from `Typography.data`.
  - Numbers are right-aligned with monospaced digits.
  - The type color comes from `ValueTypePalette`, plus the type name in the accessibility label.
  - Cells are **display-only**. Editing happens through the inline editor field or the document editor.
- **Data source:** `GridSource` exposes `rowCount`, `columns: [ColumnSpec]`, `revision`, and `cell(row:column:) -> CellContent` (a precomputed display string ≤ 256 chars, a kind, and an accessibility string).
  - Backed by `PageCache`, which holds up to 3 pages of 500 rows. `tableView(_:viewFor:row:)` must never block. A missing page shows a placeholder cell and triggers `source.prefetch(pageFor: row)`, and the page arrives through `apply(source:)`.
  - Use `NSTableViewDataSource.numberOfRows` only. Don't use `objectValueFor` bindings.
- **Dynamic columns:**
  - Build them from `ColumnSpec` (key path, title, width, alignment), with `_id` first. The column `identifier` is the key path.
  - Add and remove columns with `addTableColumn` / `removeTableColumn` inside `beginUpdates`/`endUpdates` when the key union changes. Don't rebuild everything.
  - Cap visible columns at 500. A wider `qa_edge.wide_doc` must stay usable.
- **Pinned columns:** a second NSTableView to the leading side with its vertical scroll synced (observe `NSView.boundsDidChangeNotification` on both clip views) and its selection mirrored. Don't fake it with overlays.
- **Sorting:** `sortDescriptorPrototype` on the columns. `tableView(_:sortDescriptorsDidChange:)` forwards the sort to the model, which re-queries the server. **Never sort a page client-side** and imply it applies to the whole collection.
- **Persistence:** `autosaveName = "grid.<connection>.<ns>"`, `autosaveTableColumns = true`, and hidden columns through the header context menu, stored per namespace.
- **Copy:** copy the selected rows as JSON, EJSON, shell or TSV (`NSPasteboard` with several types). A cell selection copies the value. Large copies are prepared off the main actor, with a progress toast if they take more than 300 ms.
- **Accessibility:** every column has a header title. The cell view's `accessibilityLabel` is "<field>: <value>, <type>". Row actions go in `accessibilityCustomActions`.

## OutlineTree (NSOutlineView for BSON)

- Nodes are **lazy.** `TreeNode` holds a byte range into the `BSONDocument` plus its key. Children are materialized on `outlineView(_:numberOfChildrenOfItem:)` and `child:ofItem:` and cached weakly.
- Arrays with more than 500 children are chunked into "[0…499]", "[500…999]" group nodes, then a "Show more" node. Never create 50k node objects at once.
- Three columns: Key (outline column), Value (SF Mono, truncated, tooltip), Type (a small neutral badge, no glass).
- ⌥-click expands all, but with a guard: asking to expand more than 10k descendants requires confirmation. ←/→ collapse and expand. Remember expansion with `autosaveExpandedItems` and a stable `persistentObject` (the key path).
- Editing in the tree goes through `DocumentEditorModel`, which is typed per BSON type. The tree only displays and reports intents.

## SuiteEditor (queries, pipelines, JSON)

- Vendored CodeEditTextView and CodeEditSourceEditor (MIT) with our fixes. **Treat it as our code:** add tests and fix bugs there. Tree-sitter comes from SwiftTreeSitter with the `tree-sitter-javascript` grammar for queries and pipelines and `tree-sitter-json` for documents.
- **Turn off prose features:** quote, dash and text substitution, spell check, and smart insert. Also turn off automatic link detection.
- Completion goes through `CompletionProvider` (`async`, cancellable, ranked). BisonFeatures supplies operators, sampled field paths with types, and BSON constructors. The popup is keyboard-driven: ↑↓, Return or Tab to accept, Esc to close.
- Diagnostics come from `QueryParser` (JSC) errors, shown as a gutter icon plus an underline in `systemRed`, with the message as a tooltip. Never use color alone.
- Highlighting is capped at 10k characters per line, and the JSON viewer is read-only with folding for documents over 1 MB.
- ⌘↩ runs. ⌘/ toggles a comment. ⌘+, ⌘− and ⌘0 zoom the data font. Undo is per editor.

## Testing these views (see `bison-testing`)

- **Unit:** instantiate the controller with a `FakeGridSource`, then call `loadView()` and `tableView.layoutSubtreeIfNeeded()`. Assert `numberOfRows`, the column identifiers, and the cell `stringValue` for given rows. Check that `apply(source:)` with the same revision performs no reload (spy on the reload count).
- **Snapshot:** a hosted component in a fixed-size window in light and dark, with pages loaded, a placeholder page, and a wide document.
- **Performance:** use `XCTOSSignpostMetric` around a scroll of 10k rows, with signposts in `tableView(_:viewFor:row:)`. Check `XCTMemoryMetric` when opening `qa_edge.big_doc` in the tree.
- **E2E:** grid and tree identifiers come from `AXIDs`. Use `XCUIElement.tables`/`outlines` queries and keyboard navigation.
