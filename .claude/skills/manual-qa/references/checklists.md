# Bison QA checklists

The IDs in brackets refer to `docs/SPEC.md`. Record each item as ✅ / ❌ / ⚠️ / ⏭.

## A. Smoke test (10 minutes, run every time)

1. The app launches with a fresh data directory, shows the main window with the connections sidebar, and there are no console errors (`log stream --predicate 'subsystem BEGINSWITH "app.tallhorn"' --level error`).
2. Create a connection from the QA URI, then Test connection. Every step is green [CONN-01, CONN-05].
3. Open it. The sidebar shows `qa_shop`, `qa_types`, `qa_edge` and `qa_empty` [UI-02].
4. Open `qa_shop.orders`. The first page appears within the budget [NFR-02].
5. Filter `{status: "failed"}` → Run. The results update and the count is correct (20,000).
6. Open one document in the editor, change a string, save. The diff preview is shown and the grid reflects the change [EDT-03].
7. Add an aggregation `$match` → `$group` and check the stage preview updates [AGG-02].
8. Export 100 documents to JSON. Open the file and check it is valid EJSON [IO-01].
9. Agents: enable MCP, set the connection to Read, and run `mcp.sh call find` with a limit of 5. It returns 5 documents with `passwordHash` redacted [MCP-03].
10. Toggle dark mode and take a screenshot of the main window. Nothing is unreadable.

## B. Connections

- Paste a URI with options, credentials and `+srv`. The form fields are filled correctly, and editing the form updates the URI [CONN-01/02].
- Invalid URI: the error is inline and points at the problem, not a generic alert.
- Wrong password: the auth failure message names the auth DB and mechanism. Wrong host: a timeout error within about 10 s, not a hang. Both are cancellable.
- The password is stored in the Keychain and not in the data directory: `grep -r <password> $BISON_DATA_DIR` finds nothing [CONN-06].
- TLS on against the non-TLS QA server gives a clear TLS error [CONN-04].
- SSH tunnel: if Remote Login is on and the user allows it, `ssh localhost` → 127.0.0.1:port. Test key, agent and wrong-key errors [CONN-07]. Otherwise ⏭.
- Folders, colors, rename, duplicate, delete (with confirmation), and drag between folders.
- Production flag: the red bar is visible in the window, the tabs and the editor, and every write asks for confirmation [CONN-08].
- Read-only toggle: every edit affordance is disabled, and writes through a shortcut are refused [CONN-17].
- Relaunch: connections persist and tabs are restored without results [UI-03].

## C. Browsing and views

- Sidebar: lazy loading, sizes and counts arrive after the list, the filter field works, views and time-series collections have distinct icons, and `qa_empty` shows an empty state.
- Grid on `orders`:
  - scrolling is smooth with 500 per page;
  - columns can be resized, reordered, hidden and pinned;
  - nested values show as chips, and clicking one drills in [DOC-01].
- Grid on `qa_edge.wide_doc` (500 columns): still scrollable, no layout explosion.
- Grid on `qa_edge.heterogeneous`: mixed types are distinguishable (type color or icon).
- Tree on `qa_types.all_types`: every type is labelled correctly, and Int64 `9007199254740993` is exact (not ...992) [DOC-02].
- Tree on `qa_edge.big_array`: paged with "show more" and no beachball [DOC-02].
- `qa_edge.big_doc` (10 MB): opens in under 1 s, the preview is truncated, and memory stays reasonable [DOC-08, NFR-04].
- JSON view: the relaxed/canonical toggle works and the output round-trips when copied into the editor [DOC-03].
- Pagination: next, prev, jump; page size changes; keyset paging on `_id` sort [DOC-04].
- Count on a filtered query is an explicit action, can be cancelled, and shows a timeout state [DOC-05].
- Copy rows as JSON, EJSON, shell and TSV, then paste into TextEdit to check the formats [DOC-06].
- Cancel a slow query, e.g. `{userEmail: /9999$/}` on orders (a COLLSCAN): the UI recovers immediately [DOC-09, NFR-05].

## D. Query bar

- Shell syntax is accepted: `ObjectId("…")`, `ISODate("…")`, `NumberDecimal("1.1")`, `/regex/i`, unquoted keys, comments [QRY-01].
- A syntax error shows an inline marker at the right position, and Run is disabled or explains why [QRY-02].
- Autocomplete: operators after `$`, field paths with types, BSON constructors, enum values for `status` [QRY-03].
- History: every run is recorded, can be searched and pinned, and re-running restores all fields [QRY-04].
- Filter, project, sort, collation, limit and skip all combine correctly.
- Undo and redo in the editors, and copy and paste of a large filter.

## E. Editing (data safety: be thorough)

- Type menu: change int32 → int64 → decimal and save. Check the stored type with the tree view or mongosh [EDT-01].
- Decimal128 `12345678901234567890.1234567890` round-trips exactly. Dates keep milliseconds and the timezone display is correct [EDT-08].
- Raw EJSON mode ↔ tree mode, with invalid JSON blocked on switch [EDT-02].
- Save sends only the changed fields: edit field A in Bison while field B is edited in mongosh, save, and check that B survives [EDT-03].
- Conflict: change the same field in mongosh first. Bison detects the conflict and does not overwrite silently.
- Inline cell edit keeps the type [EDT-04].
- Insert (blank and from a template), duplicate, delete, and multi-select delete, each with confirmation [EDT-05].
- `qa_edge.weird_keys`: editing a document with `""`, dotted and `$` keys does not corrupt it.
- `qa_edge.validated`: an insert without `name` shows the server validation error readably.
- String `_id`, int `_id` and object `_id` documents can be edited and deleted.

## F. Aggregation

- Add, reorder (drag), disable and delete stages. The preview updates per stage with a debounce and can be cancelled [AGG-01/02].
- `$lookup` from orders to users works in the preview.
- `$out` in the pipeline: the preview never writes (check the target collection doesn't exist), and a full run asks for confirmation [AGG-03].
- Raw text mode ↔ stage list round-trip [AGG-07].
- `allowDiskUse` option, large `$group` on 100k orders, time to result.

## G. Indexes, explain, schema

- Index list shows usage stats. Create `{userEmail: 1}` from the form and from JSON, then drop it (with confirmation), then hide and unhide it [IDX-01/02].
- Explain `{userEmail: "user1@example.com"}` shows COLLSCAN. After creating the index it shows IXSCAN, and the examined/returned counts make sense [EXP-01].
- Schema sampling on `users`: `legacyField` is present on about 10% of documents, and the types are right for `heterogeneous.value` [SCH-01].

## H. Import and export

- Export `orders` (100k) to NDJSON and CSV: progress, cancel, the file is valid, and the time is reasonable [IO-01].
- CSV flattening of `items` arrays is as documented.
- Import the NDJSON back into a new collection. The counts match and the types are preserved (Decimal128 and Date) [IO-02].
- Import a malformed file: an error report, and stop or continue on error works.

## I. Agents (MCP): security critical

Setup: Settings → Agents → enable. Get the connection id from `mcp.sh call list_connections '{}'`.

- Global switch off: every call returns an actionable error [MCP-01].
- Level **Blocked**: the connection is absent from `list_connections`, and any call using its id → `denied` [§6.2].
- Level **Show in app**:
  - `find` → `denied`.
  - `get_schema` returns names and types with no values.
  - `count` returns a bucket.
  - `show_query` opens a tab in Bison, and the result has **no documents** [MCP-35, §6.4].
- Level **Read**:
  - `find` is capped at 50 by default and 500 max, and `truncated` + `next_cursor` work [MCP-32].
  - `passwordHash` and `apiToken` are `"[redacted]"`, including:
    - with `projection: {passwordHash: 1}`
    - in `aggregate` with `$project`
    - with `$replaceRoot`
    - in `distinct`
    - in error messages [MCP-03/34]
  - Writes → `denied`.
- Level **Read-write**:
  - `update_documents` with `filter: {}` → `invalid_argument` [MCP-25].
  - `delete_documents` with a real filter → the approval panel appears. It shows the client, connection, namespace, the operation verbatim and the affected count [MCP-21].
  - Deny → `user_rejected`. Allow → done. Wait 120 s → deny with a timeout [MCP-22].
  - Return must not approve; Esc denies.
  - Kill `mcp.sh` while the panel is open → the panel disappears and the audit log shows a cancellation.
- Forbidden operators are rejected at any depth: `$where` inside `$and`, `$function` in `$expr`, `$accumulator` in `$group`, `$out` inside `$facet`/`$lookup` sub-pipelines [MCP-30/31].
- Database allowlist: `$lookup` or `$unionWith` into a database that isn't allowed → `denied` [MCP-02].
- Production connection: the level is capped, every write asks, and the first `show_query` in a client session asks once [MCP-04/37].
- App control:
  - `open_collection`, `show_query`, `show_document`, `open_pipeline_in_builder`, `list_open_tabs`, `focus_tab` and `get_current_selection` all behave as specified.
  - Bursts reuse the same tab.
  - Focus behaves per the setting [MCP-38].
- Bison not running: `mcp.sh tools` launches it hidden (no Dock icon until a window is needed), and tools answer within 10 s [MCP-10].
- Rogue peer: a copy of `bison-mcp` re-signed ad hoc (`codesign -f -s - copy`) is **refused** by the app [MCP-11].
- Audit log: every call above is present with the correct decision, with no document bodies and no secrets [MCP-40/41].
- `tallhorn://query?...` link: it prefills and never executes, and asks for confirmation [MCP-15].
- Protocols: `mcp.sh tools` (legacy) and `mcp.sh modern tools/list` both work. The tool list is identical and deterministic [MCP-12].

## J. Free, and updates

- A fresh QA install has every feature: New Dashboard makes a dashboard that opens, and Settings ▸ Agents has the switch, off, which asks for consent before anything listens [FREE-01].
- No menu, window or text offers a purchase, a trial or a licence key [FREE-01].
- Without `BISON_LATEST_VERSION` there is no Check for Updates… and no Updates section in Settings ▸ General [UPD-03]. With it (`9.9.9`, `9.9.9@99.0`, `current`, `error`, `slow`), walk the section "New versions" of `docs/qa/MANUAL-QA-CHECKLIST.md` [UPD-01, UPD-02]. Nothing contacts tallhorn.app.

## K. Visual design and HIG (look at the screenshots)

- Standard macOS chrome: unified toolbar, sidebar material, system accent color, no custom title bars.
- Consistent spacing (4/8 pt grid), aligned baselines in forms, no clipped or overlapping text at the default window size **and** the minimum window size.
- Typography: SF Pro for UI, SF Mono for data and code, a consistent size hierarchy.
- BSON type colors are the same in the grid, tree, editor and JSON view.
- Every state is designed: empty (no connections, empty collection, no results), loading (skeletons or spinners, no layout jumps), and error (inline, actionable, never a raw stack or C error).
- Dark mode and light mode both look intentional, with contrast ≥ 4.5:1 for text.
- Increase Contrast and Reduce Transparency (System Settings → Accessibility → Display) still look right.
- Reduce Motion is respected.
- Icons are SF Symbols, consistent weight, no mixed styles.
- Destructive actions are red and never the default button.

## L. Accessibility

- VoiceOver (⌘F5): the sidebar, grid (row and column headers announced), tree, forms and approval panel are all readable and operable.
- Full keyboard access: Tab reaches every control, focus rings are visible, and there are no keyboard traps.
- Every button has an AX label. `ui.sh tree` shows no unnamed `AXButton` elements.

## M. Robustness

- Stop the cluster mid-query: an error state, then reconnect when it's back, with no crash.
- Sleep and wake with a connection open: it reconnects silently or shows a clear state.
- Two windows on the same connection: edits in one refresh the other or show a stale indicator.
- Quit with unsaved editor changes: you are asked to save or discard.
- Memory after 10 minutes of browsing `orders` (`footprint Bison` or Activity Monitor): no unbounded growth [NFR-04].
- Launch time from a cold start to the main window (`time` + `ui.sh find`) [NFR-01].
