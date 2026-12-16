# Manual QA checklist

Hands-on checks of everything built so far, done by a person in the running app before release (Definition of Done, item 4). Automated tests cover logic, so this list covers how things look, feel and behave together. The `manual-qa` skill drives parts of it; the rest needs a person.

**How to use it**
- Tick a box only after trying it yourself in a Debug build. Open an issue for anything wrong.
- Test against the local servers, never real connections:

  | Connection | What it's for |
  |---|---|
  | **Sample Data** | MongoDB's sample datasets (`sample_mflix`, `sample_airbnb`, `sample_analytics`, `sample_supplies`, `sample_geospatial`, `sample_training`, `sample_weatherdata`), about 440k documents |
  | **QA Shop** | `qa-env.sh` seed: `qa_shop` (5k users, 100k orders, a view, a time-series collection), `qa_types` (every BSON type), `qa_edge` (huge, deep and odd documents) |
  | **Sample Data (Production)** | the same server, marked production and read-only |
  | **Sharded Cluster** | a local sharded cluster (staging) |
  | **Unreachable** | nothing listens there: the error states |

- Unless a check says otherwise, try it in **light and dark**, at the **minimum window size (940×600)** and at a large size.

---

## Query Builder and scripts (QRY-05, QRY-09, QRY-10) ✅

Reviewed 2026-09-30 in the Debug build against Sample Data and QA Shop.

**Target and editor**
- [x] The Query Builder is the first sidebar row and opens in the detail pane.
- [x] Connection, database and collection menus; changing the connection clears the database and collection.
- [x] The editor highlights JavaScript; ⌘↩ runs; ⌘. cancels.
- [x] Before anything runs, the output shows only "Write a Query": no tabs, no view switch, and an empty status bar.
- [x] The separator between the editor and the output is a thin line and can be dragged.

**Single statements**
- [x] `find` with sort, projection and limit shows documents in Table, Tree and JSON.
- [x] `aggregate` (including `$lookup`) shows its results; `countDocuments` shows one number.
- [x] `distinct` shows values; Show More reads the next page.
- [x] A bare filter or pipeline runs on the chosen collection.
- [x] A syntax error underlines its position in the editor.

**Scripts**
- [x] Several statements, loops and functions run; `print`, `printjson` and `console.*` appear in Console.
- [x] Each database call is listed in Console; the last query's documents appear in Results.
- [x] Console and Results tabs switch; the status bar reads "Script finished · …", "Script stopped with an error" or "Script cancelled".
- [x] A script error names its line and underlines it.
- [x] ⌘. stops a running script, even a loop.
- [x] Copy puts the whole console on the clipboard; Clear empties it.

**Writes**
- [x] A script's first write to each collection asks for confirmation; declining stops the script. (Since 2026-10-04: the first write of each *kind* asks; see below.)
- [x] On a production connection the confirmation asks for the name to be typed; on a read-only connection the write is refused.
- [x] A single `$out`/`$merge` pipeline asks before it runs.

**Saved queries (QRY-05)**
- [x] Save opens the sheet (name, folder, available on this collection or any); rows are well spaced.
- [x] Saved queries list by folder, filter by search, open, rename and delete.
- [x] An opened saved query offers Save changes after an edit.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] A declined write inside `try…catch` in a loop stops the script; nothing more is asked or written.
- [ ] `updateOne(f, { a: 1 })` and `replaceOne(f, { $set: … })` are refused before any confirmation.
- [ ] find/count/distinct options and collations work; options Bison can't honour (e.g. `ordered: false`) are refused with a reason.
- [ ] A document with numeric-looking keys and whole-number doubles keeps its key order and types when a script writes it back.
- [ ] An error in `async function main(){…}; main()` fails the run with its line.
- [ ] `ISODate("2026-01-01 00:00:00")` is UTC in a script and in a single statement.
- [ ] `insertMany` of 150,000 documents succeeds (sent in batches).
- [ ] ⌘Z after Clear Filter or a history pick doesn't crash; typing in a 5,000-line script stays responsive.
- [ ] Opening a saved query over unsaved text asks first; Cancel keeps the text.
- [ ] After changing the connection picker, Show More loads the next page of the original results.
- [ ] Disable a half-typed stage, switch to Raw and back: the stage is still there.
- [ ] With Settings ▸ query time limit at 10 min, a script `updateMany` running longer than 60 s completes; at 10 s it stops saying it reached the time limit and some documents may already have been changed.
- [ ] A script reading 1–2 MB documents with `find().toArray()` doesn't spike memory (batches stop at 16 MiB).
- [ ] A whole-number double read by a script: `typeof` is "object", `+1` works, `print` shows 5, and it stays a double when written back.
- [ ] `aggregate(…).sort(…)` and `find().allowDiskUse()` are refused with a reason; `Promise.reject(new Error("x"))` fails the run.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] The open saved query's name shows in the bar ("— Edited" once changed); Save refuses text for another collection.
- [ ] Rename… and Delete… (confirmed) from the saved list; with "Named in Query" the list follows the named collection.
- [ ] Disconnecting during a run stops it and says why.
- [ ] A 150,000-document `insertMany` prepares in about a second, and its confirmation stays responsive.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] `db.orders.insertOne({}); db.orders.find().forEach(d => db.orders.replaceOne({_id: d._id}, d))` asks twice: once for the insert, once for the first replace.
- [ ] `db.events.insertOne({}); db.events.createIndex({at: 1}, {expireAfterSeconds: 60})` asks for the TTL index, with its warning.
- [ ] `db.getSiblingDB("shop\u0000x").c.deleteMany({})` is refused before anything is asked.
- [ ] ⌘. during a long `updateMany` warns in Console that the write may still have been applied.

---

## Connections (CONN-01…08, 16, 17)

- [ ] ⌘N opens New Connection; pasting a `mongodb://` or `mongodb+srv://` URI fills the form, and editing the form updates the URI.
- [ ] New Connection's tabs (General … Agents) fit inside the sheet on every macOS you have, and each tab's content stays inside the sheet's edges: nothing cut off at either side.
- [ ] Every form field (hosts, SRV, replica set, auth source, username, password, mechanism, read preference, direct connection, app name, timeouts, extra options) is saved and read back.
- [ ] SCRAM-SHA-1 and SCRAM-SHA-256 sign in; a wrong password says so plainly.
- [ ] TLS on/off, CA file, allow invalid certificates and hostnames.
- [ ] Test Connection shows each step (resolve, connect, authenticate, `hello`) with pass/fail, timing and a fix for common failures.
- [ ] The password is stored in the Keychain: it isn't in the URI shown, an export or a log.
- [ ] Folders, color and environment; production shows the red window bar and sidebar badge.
- [ ] A read-only connection refuses every write from the UI.
- [ ] Unreachable shows a human-readable error with the raw details under a disclosure.
- [ ] Edit, duplicate and delete a connection; deleting also removes its saved queries.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Choose a CA file and a client certificate, relaunch the sandboxed build, connect.
- [ ] With the CA file moved away or deleted, an agent's `count`, `find`, `open_collection` and `open_query_in_builder` read only "A file the connection “X” uses (its CA file or client certificate) can't be opened…": no file name, path or system error. Bison names the file, with the path under details.
- [ ] Move the CA file, then delete it: the saved path follows the move, then a clear message names the missing file.
- [ ] Edit Other Options on a connection with a secret option (`tlsCertificateKeyFilePassword`), then reconnect: it still works.
- [ ] Duplicate that connection, delete the original, connect the copy.
- [ ] `tlsAllowInvalidCertificates=yes` in the URI shows the TLS warning.
- [ ] Agents ▸ Only These: Return adds a line, a pasted CRLF list splits, an empty list blocks Save.
- [ ] Disconnect (or edit) during "Connecting…": nothing connects afterwards.
- [ ] `maxPoolSize=1` in the URI works (no hang).
- [ ] `w=5` on a single-node replica set shows "The write wasn't confirmed".

**SSH tunnel (CONN-16)** — use this Mac as the SSH server (System Settings ▸ General ▸ Sharing ▸ Remote Login, with your key in `~/.ssh/authorized_keys`) and a QA server's host and port as the MongoDB target.
- [ ] The SSH section: the toggle, server, port, user, Sign In With, SSH Config and Host Key rows, and the notes (ssh-agent including 1Password and Secretive, ProxyJump and ProxyCommand unavailable; Keychain) read well in light and dark at 940×600.
- [ ] Password sign-in connects. After saving, the password appears nowhere: not in the URI, an export or a log; Edit shows it masked.
- [ ] Key sign-in: Choose… opens in `~/.ssh` with hidden files shown; an encrypted key with its passphrase connects; a wrong passphrase or a key the server doesn't know says so plainly at SSH Sign-In.
- [ ] `~/.ssh/config`: after choosing it, a `Host` alias as the server, with User and Port left empty, uses the alias's HostName, User and Port; an alias with ProxyJump or ProxyCommand is refused with a readable explanation.
- [ ] First connection: the host-key sheet shows the server, key type and SHA-256 fingerprint (compare with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`). Cancel stops the connection; Trust and Connect connects, and the key shows in Edit Connection ▸ SSH. Return doesn't trust; Esc cancels.
- [ ] Changed host key (point the connection at another SSH server under the same name and port): connecting fails with "SSH host key has changed" and no prompt; Forget in the SSH section, then the next connection asks again.
- [ ] Test Connection lists SSH Server, SSH Host Key, SSH Sign-In and SSH Tunnel before MongoDB's steps; a failed SSH step marks the rest "Not reached". The tunnel is gone afterwards (`lsof -nP -iTCP -sTCP:LISTEN | grep Bison`).
- [ ] A replica set connection string shows the "first host only" note before connecting; a `mongodb+srv` string is refused in the SSH section, and Save and Test Connection are disabled.
- [ ] With TLS on, the SSH section explains the 127.0.0.1 certificate check; Allow Invalid Host Names turns the option on only when clicked.
- [ ] Drop the tunnel while connected (turn Remote Login off, then on): the sidebar shows the orange reconnecting symbol with a tooltip, and browsing works again once it's back. Left off, the connection fails after about a minute with a readable error, raw details under a disclosure, and Try Again.
- [ ] Disconnect, a changed SSH server in Edit, and Delete each stop the tunnel: no Bison listening port is left (`lsof` as above).
- [ ] Duplicate keeps the SSH settings and secrets; the copy connects without typing them again.
- [ ] After relaunch the key and config files still open, also after moving the key file within its folder.
- [ ] An agent (`find`, `open_collection`, `open_connection`, `run_saved_query`, `open_query_in_builder`) on an SSH connection whose key isn't trusted: no question appears; the agent reads "Bison hasn't checked the SSH server key…"; the sidebar says "SSH server key not checked yet" and Retry asks.
- [ ] An agent on a failing SSH connection (wrong host, refused sign-in, missing key file, changed key) reads only "The SSH tunnel for “X” couldn't open…", with no host, user or path; Bison shows the full problem.
- [ ] `open 'tallhorn://open?connection=<uuid>'` on an untrusted SSH connection: no question; the connection says to connect from the sidebar.
- [ ] A dashboard widget on an untrusted SSH connection: no question on interval refresh or after a git pull; Refresh by hand asks.
- [ ] The widget builder asks over its own sheet; closing the builder withdraws the question.
- [ ] With the editor open, a question from the sidebar waits for the editor to close; Test Connection's own question shows over the editor.
- [ ] Cancel, Save, close or Test again during Connect or Authenticate against a slow host: nothing spins, and the tunnel port (`lsof`) goes only after the step ends.
- [ ] Demo mode: Test Connection with SSH shows SSH Server failed, with the rest Not reached.
- [ ] A config with Include or Match, or an unknown server name, shows the notes; Save and Test still work.
- [ ] After changing the SSH server or port, the question names the server whose key was trusted before.
- [ ] An agent opens a dashboard whose widget is on an untrusted SSH connection; break the file (conflict markers), Reload Dashboards, fix it, Try Again: the widget says "SSH server key not checked yet" and no question appears. Refresh by hand asks.
- [ ] Start adding a widget on an untrusted SSH connection (the builder asks); an agent's `open_dashboard` of another dashboard withdraws the question, and of this one brings back neither the builder nor the question. Reopening it yourself brings the builder back, and choosing a database or collection asks in its sheet.
- [ ] Open `tallhorn://query?…` (or `pipeline`) on an untrusted SSH connection and confirm the prefill: no question; the connection says to connect from the sidebar.
- [ ] A large import on one tunnelled connection while another runs queries: both finish, and a network pause never leaves Bison hung at 100% CPU.
- [ ] With a connection open through a tunnel, `nc 127.0.0.1 <port>` (port from `lsof -nP -iTCP -sTCP:LISTEN -c Bison`) is disconnected at once, and Bison keeps working.
- [ ] After a host key change, Test Connection shows SSH Server passed, SSH Host Key failed, and no spinner.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] TLS on against a plain server says the server didn't answer the TLS handshake (from Test Connection and from the sidebar); a self-signed server says the CA isn't trusted; a wrong host name says so.
- [ ] `authMechanism=SCRAM-SHA-1` for a SHA-256-only user says to remove `authMechanism`.
- [ ] A misspelled option (`retryWrite=true`) is pointed out with "Did you mean “retryWrites”?".
- [ ] Test results dim after changing the connection string, password, files or SSH settings, not the name or color.
- [ ] An SSH config alias that needs ProxyJump is flagged as it's typed; Test and Save stay off.
- [ ] Test Connection's steps finish quickly against a local server (no 0.6 s tail).

---

## Main window and sidebar (UI-01…03, UI-05)

- [ ] With no connections, the detail pane shows "New Connection…"; the toolbar and ⌘N always offer it.
- [ ] Expanding a connection connects and lists databases; expanding a database lists collections; views and time-series collections have their own icons.
- [ ] Each collection shows Documents, Aggregation and Indexes rows; Recents lists recently visited collections.
- [ ] Each collection keeps its section, query and pipeline when you come back to it.
- [ ] The window title is the collection name (a dashboard's title for a dashboard); native window tabs work. (More windows with their own selection come later, UI-01.)
- [ ] The toolbar has three groups at most, each item has a tooltip, and every command is in the menu bar with its shortcut.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Filtering the sidebar never leaves a database spinning.
- [ ] With a `readAnyDatabase` user, the connection overview shows dashes for `config` and `local`, loads the other databases and shows the document total.
- [ ] Pressing an overview's Refresh and leaving at once stops its requests.
- [ ] Connection ▸ Refresh keeps every collection's un-run query text.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] While a connection connects: elapsed time and Cancel in the pane, Cancel Connecting in its menu and in Connection (⌥⌘K).
- [ ] Stop the server under a connected connection: the sidebar shows the orange unreachable warning, which clears when it's back.
- [ ] Disclosure triangles open and close at once and stay that way; Refresh keeps open databases open.
- [ ] A collection chosen from Recents or by an agent opens its connection and database rows.
- [ ] Tab from the sidebar moves into the pane; ⌘L, ⌥⌘L and ⇧⌘L go to the query, results and sidebar.
- [ ] The sidebar filter sits at the foot, Escape clears it, and no match shows "No Results".
- [ ] Quit (⌘Q) with a sheet open quits; with unsaved edits in the editor it asks first.
- [ ] With unsaved edits, Quit from the Dock (and with the main window minimized) asks too; Cancel keeps everything.
- [ ] Tab from the sidebar with Indexes or a dashboard selected moves on to the sidebar's filter field.

---

## Connection and database overviews (UI-08, UI-09)

- [ ] Selecting a connected connection lists its databases with sizes and counts; system databases are dimmed.
- [ ] Selecting a database lists its collections with documents, sizes, average document, indexes and property badges.
- [ ] Columns sort; the summary line matches the table; double-click opens.
- [ ] An empty database or connection shows an empty state with Refresh and no header.
- [ ] A user without stats privileges sees the "stats unavailable" notice, not an error.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] A collection with a TTL index shows the TTL badge; on the sharded cluster, a sharded collection still on one shard shows Sharded.
- [ ] The database summary says "storage"; the connection overview's Collections column matches each database's overview.
- [ ] VoiceOver reads "Not available" with a reason for every dash.

---

## Documents (DOC-01…06, 08, 09)

- [ ] Table: `_id` first, nested values as `{n fields}` / `[n]` chips, click a chip to drill in, resize and reorder columns.
- [ ] Tree: expand and collapse; arrays over 500 items page with "Show 500 more".
- [ ] JSON: relaxed/canonical switch; documents over 1 MB start folded.
- [ ] Page size 20/50/100/500, previous/next, jump to page.
- [ ] Empty filter shows the estimated count; with a filter, Count runs on request and can be cancelled.
- [ ] Copy rows or cells as JSON, EJSON, shell syntax and TSV; paste into another app and check.
- [ ] A document over 4 MB (`qa_edge`) opens in the tree view with previews cut at 256 characters.
- [ ] A slow query shows progress and can be cancelled; it stops at the configured `maxTimeMS`.
- [ ] Every BSON type in `qa_types` shows with its own color and label, with the same palette in table, tree and JSON.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Pinned, hidden and reordered columns and their widths survive a relaunch; Show All Columns restores them.
- [ ] Clicking a `{…}` or `[…]` chip opens it in the tree view.
- [ ] Click a cell: ⌘C copies that cell, Esc returns ⌘C to rows, "Copy Value as…" works, TSV defuses formulas.
- [ ] A `tallhorn://query` link into a closed collection fills in and runs nothing ("Not Run Yet").
- [ ] An empty collection keeps the query bar and status bar, and a draft filled in on it can be run.
- [ ] A failed query keeps the previous results with a banner; a cancelled one keeps its page, Count and Export.
- [ ] Editing a cell, then Next Page or ⌘↩, never writes into another document.
- [ ] Mixed `_id` types page through every document; Count with a case-insensitive collation is right.
- [ ] The Canonical switch re-renders the JSON view; the JSON view shows `0.1`, not 20 digits.
- [ ] Cancelling a query on a connection with `readPreference=secondary` stops it quickly.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] The Query menu: Run, Cancel, Count, Previous/Next Page (⌘[ ⌘]), Insert (⇧⌘I), Explain, Export (⇧⌘E), Copy As, Table/Tree/JSON (⌘1–3), History (⌘Y) act on the pane on screen.
- [ ] Go to Page… reads the page asked for, and paging on from there works.
- [ ] "Not Run" shows next to Run while the query text differs from the results; a slow query and Count show elapsed time.
- [ ] A view's documents can't be inserted, edited, duplicated or deleted.
- [ ] Show All on a 10 MB document in JSON never beachballs.
- [ ] Settings ▸ General ▸ "Show documents as" opens new collections in that view.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] With the projection `{ _id: '$userEmail' }`, Delete Document… and inline edits are refused and say the projection changes `_id`.
- [ ] An inline edit of a UUID (legacy subtype 3) cell keeps subtype 3.

---

## Query bar and history (QRY-01…04)

- [ ] Filter, Project, Sort, Collation, Limit and Skip accept shell syntax (`ObjectId(…)`, `ISODate(…)`, `/regex/i`, unquoted keys, comments).
- [ ] A parse error is marked at its position.
- [ ] Autocomplete offers operators, field paths with types, BSON constructors and small enum values.
- [ ] History lists every run query; search, re-run and pin work.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] An error says where ("Filter, column 12: …") and goes as soon as the text changes.
- [ ] Inside quotes, a field's string values are suggested and completed inside the quotes; field suggestions show presence.
- [ ] A cancelled or failed run is in History as "Didn't finish"; ↓ from the search field selects the first entry.
- [ ] Turning off Settings ▸ General ▸ suggestions stops the popup in the query bar and stage editors.

---

## Editing documents (EDT-01…06, EDT-08)

- [ ] The document editor changes values and types (every type in the menu), adds and removes fields, and reorders keys.
- [ ] Raw EJSON mode switches both ways with the tree; invalid text is refused on switch.
- [ ] Save shows a diff and writes only the changed fields; a concurrent change is reported, not overwritten.
- [ ] Inline cell edit in the table keeps the value's type.
- [ ] Insert (from template or blank), duplicate, delete and bulk delete, each confirmed where it should be.
- [ ] Bulk update/delete by filter shows "N documents will be affected"; production asks for the collection name.
- [ ] Dates use a picker with a time zone and show UTC and local; Int64 and Decimal128 stay exact after a save.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Typing 20 over 15.0 saves 20.0; a full date can be typed; an invalid value shows its error under the row.
- [ ] Renaming a field and pressing ⌘S without Return applies the rename.
- [ ] Raw EJSON keeps `"a--b"` exactly (no smart quotes or dashes).
- [ ] Renaming a field (not the last) under a projection keeps the hidden fields.
- [ ] On production, Save shows the confirmation over the editor, and Cancel writes nothing.
- [ ] "Load Server Version", then Save, closes the editor.
- [ ] The date picker switches between Local and UTC and keeps seconds and milliseconds.
- [ ] An agent's `show_document` opens read-only, Unlock works, and it's refused while you have unsaved edits.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] Inline-edit and editor-save fields named `a.b`, `$x` and `""` (`qa_edge`) on MongoDB 5.0+: only that field changes.
- [ ] Raw mode shows a field per line; broken text says its line and column; a top-level array is refused.
- [ ] VoiceOver reaches each row's disclosure, name, type and Field actions; Escape drops what was typed.
- [ ] A validation failure lists the failing rules; a duplicate key names the value.
- [ ] Confirmations say "1 document will be affected" (not "1 documents") and the destructive button is red.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] A document with a field like `{ meta: { "$oid": "…" } }` (MongoDB 5.0+) won't switch to Raw and says why; saving from the tree leaves `meta` untouched.
- [ ] With Detect conflicting changes off, reorder fields while another client changes an untouched field: saving shows a conflict instead of reverting it.
- [ ] A confirmation for `updateMany({}, …)` shows "The filter matches every document in the collection."

---

## Aggregation (AGG-01…05, AGG-07)

- [ ] Add, remove, reorder (drag), enable and disable stages; the operator menu changes the stage.
- [ ] Each stage shows its preview count; the split between stages and output drags.
- [ ] `$out`/`$merge` never run in preview; a full run asks first (typed on production).
- [ ] Run shows results in Table, Tree and JSON; `allowDiskUse` works.
- [ ] Stage templates and operator help.
- [ ] Raw pipeline text switches both ways with the stage list.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] A stage the server refuses shows its message; later stages say "not run"; a failed run reads "Failed".
- [ ] Add Stage keeps `$out`/`$merge` last; one elsewhere is a stage error; text mode's Run reads "Run & Write…".
- [ ] On production, a `$merge` into another collection asks to type that collection's name; the status names what was written.
- [ ] Switching Text → Stages with a `// note` before the `[` stops once too.
- [ ] Switching Text → Stages with plain comments stops once and points at the comment.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] While a long `$merge` runs, Run is off; Cancel says the target may hold part of the output.
- [ ] Explain on a pipeline ending in `$out` says "$out isn't explained: Explain never writes" and creates nothing.

---

## Indexes, explain, schema (IDX-01, IDX-02, EXP-01, SCH-01)

- [ ] The index list shows keys, name, flags (unique, sparse, partial, TTL, hidden), size and usage.
- [ ] Create an index from the form and from JSON; drop (confirmed); hide and unhide.
- [ ] Explain on a find and an aggregate shows the summary card (stage, index, keys and documents examined, returned, time) and the raw JSON.
- [ ] Autocomplete uses the sampled schema of the collection.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Create Index on production: the confirmation appears over the form, Cancel creates nothing, and a unique index over duplicate values shows E11000 in the form.
- [ ] The index JSON field keeps quotes and dashes as typed.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] A unique index over duplicate values says which field has duplicates and how to fix it.
- [ ] The untouched Create Index form's JSON is `keys: {}`; sizes read like Finder's ("16 KB").
- [ ] With a 10 s query time limit, building an index that takes longer completes.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] TTL "30d", "1.5" or "-1" is an error; "86400" reads "1 day" under the field.
- [ ] Creating a TTL index always asks, with the warning and a red button; on production it asks to type the collection's name.

---

## Export (IO-01)

- [ ] Export the current query and the whole collection as JSON array, NDJSON (relaxed and canonical) and CSV (chosen fields, dot notation).
- [ ] Progress and Cancel work on a large collection (`sample_training.grades`).
- [ ] Re-importing canonical EJSON elsewhere keeps exact types.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] Disconnecting during an export or a script doesn't crash.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] The export sheet shows the query it applies and offers Matching the Query / Whole Collection.
- [ ] Disconnecting during an export stops it at once and the window's banner says nothing was saved.

---

## Dashboards (DSH-01…08)

- [ ] Create a dashboard; it's a `.dashboard.json` file in the chosen folder; choosing a git folder is remembered.
- [ ] Widgets name connections by alias; opening on another Mac asks which connection to use.
- [ ] Chart (bar, line, area, points, pie), Table, Number and Text widgets.
- [ ] Opening runs widgets, Refresh (⌘R) re-runs, auto-refresh every 1/5/15 minutes, Cancel (⌘.).
- [ ] Production widgets ask before running; writes and server-side JavaScript are refused.
- [ ] Edit mode (⌥⌘E): title, Add Widget (⌥⌘A), move, edit, remove; Undo works.
- [ ] The widget builder: sampled fields, channel wells, binning, filters, live preview; Build ↔ Query.

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] A `git pull` while a dashboard is open: Reload shows it; an edit made before Reload isn't saved, and a banner says why.
- [ ] Edit, open another dashboard, ⌘Z: nothing happens, and nothing crashes.
- [ ] An agent removes a widget; ⌘Z restores it.
- [ ] Widgets and the widget builder on a production connection load right away, with no "Run on …" step.
- [ ] Build → Query keeps a typed query; removing a scatter's X keeps Y; removing Group By promotes Then By; filter cards keep typed text.
- [ ] ⌘C and "Copy as TSV" from a dashboard table are exact, and TSV defuses formulas.
- [ ] A file with absurd build values (index 3e9, bin size 1e19, "last 1e9 years", a NUL in a field) opens without crashing.
- [ ] Charts on nested fields (`sum(items.price)`) show correct values, "Other" included.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] Renaming a dashboard updates its sidebar row and the window title at once.
- [ ] A widget with an invalid or unsafe query shows the reason and Edit Widget… (no Try Again); a cancelled one shows Run.
- [ ] Number-binned bars rise from zero, cover their bins and stack by series, with no legend for a single series; VoiceOver reads chart marks and metrics with their values.
- [ ] ⌘C on one cell of a dashboard table copies that value.

---

## Settings (§4.8)

- [ ] Settings opens with ⌘, as a Settings window with toolbar panes, not a sheet.
- [ ] General ▸ Documents: default view, page size and query time limit take effect (open collections at their next Run).
- [ ] General ▸ Editor: the data font size changes grids, trees and editors at once (VoiceOver reads "12 pt"); suggestions switch off and on.
- [ ] Privacy says Bison collects nothing; its link opens System Settings ▸ Privacy & Security ▸ Analytics & Improvements.
- [ ] General has an Updates section only when the app has an address for newer versions (a run with `BISON_LATEST_VERSION`, or the disk image).
- [ ] Agents pane: see the next section.

---

## Agents (MCP) (UI-07, MCP-01…42) 🧪

**Protocols and transport**
- [x] Legacy (`initialize`) and 2026-07-28 stateless requests list the same 34 tools, deterministically; 2025-06-18 is accepted.
- [x] Wrong or missing token → 401; foreign `Origin` or `Host` → 403; not reachable from the network interface.
- [x] The global switch turns the server off and on with the same address and token.

**Levels**
- [x] Blocked connections are absent from `list_connections`; their id → `not_found`.
- [x] Show in App: `find` refused; `get_schema` has no values; counts come back as buckets; `show_query` opens a tab and returns no documents; filtered counts stop at 30 a minute.
- [x] Read: 50 documents by default, 500 at most, paging with `next_cursor`; a forged cursor is refused.
- [x] Writes are refused at Read, on production (capped at Read) and on a read-only connection.

**Safety**
- [x] Redacted fields (`passwordHash`, `apiToken`) stay hidden in results, projections, aliases, `$getField`, `$objectToArray`, `$replaceRoot`, `distinct`, `$lookup` results and sub-pipelines, sorts, filter oracles and server errors.
- [x] Editing the redacted-field patterns in Settings applies immediately.
- [x] `$where`, `$function`, `$accumulator`, `$out` and `$merge` are refused at any depth (`$and`, `$expr`, `$group`, `$facet`, `$lookup`).
- [x] `$collStats`, `$indexStats`, `$planCacheStats` and `$listSessions` are refused at any depth.
- [x] Empty-filter updates and deletes, more than 100 inserted and more than 1,000 affected documents are refused.
- [x] Document content reaches the agent inside `<untrusted-data-…>` tags.
- [x] More than 5 denials in a minute lock the client out for 5 minutes, and renaming it doesn't help; 120 calls a minute at most.
- [x] The app shows a banner when a client is paused (name marked unverified), and **Let It Continue** lifts the pause.
- [x] Database allowlist (MCP-02): agents see and use only the listed databases (arguments, `$lookup`/`$graphLookup`/`$facet` targets, cursors, tabs, selection, dashboards, saved queries).
- [x] Removing a default redacted-field pattern shows a warning with **Restore Defaults**.

**Approval panel**
- [x] It shows the client (marked unverified), connection, namespace, the exact operation and the affected count.
- [x] Return doesn't approve; Esc denies; Deny, Allow Once and Allow for 15 Minutes work; no answer denies after 120 s.
- [x] If the client disconnects, the panel closes and nothing runs.
- [x] Production `show_query` asks once per client session.
- [x] "Never confirm" lets non-production writes through without a panel.
- [ ] The notification offers Allow/Deny as a second channel (not tested: Notification Center can't be read here).
- [x] Production connections offer agents at most Read (SPEC MCP-04 updated to match).
- [ ] The panel doesn't take focus from the app the user is typing in (it's a non-activating panel).

**Setup**
- [ ] Connect a Client (MCP-14): each client gets one-click setup or a copyable snippet; Add to File… keeps everything outside Bison's entry; the status shows after saving.

**App control**
- [x] `open_connection`, `open_collection`, `show_query`, `show_document`, `show_explain`, `open_pipeline_in_builder`, `list_open_tabs`, `focus_tab`, `close_tab` and `get_current_selection` behave as specified; bursts reuse the same tab.
- [x] `activate: false` leaves Bison in the background; by default it comes forward.
- [x] Agents can open and run single queries in the Query Builder, but never scripts or pipelines that write.
- [x] Saved-query and dashboard tools respect levels; widgets refuse `$where`/`$out`; deleting a dashboard asks first.
- [x] A `tallhorn://query` link asks first, warns about server-side JavaScript, and fills in without running.

**Audit and activity**
- [x] Every call is recorded with its decision; documents are omitted; the token and redacted values never appear.
- [x] A request abandoned while waiting for approval is recorded.
- [x] The status-bar robot shows the number of requests waiting for approval, and the feed lists them; each row says its outcome.
- [x] Agent Activity filters by client (part of the name), connection, decision and period, with a Connection column.
- [ ] Selecting a call in Agent Activity shows its details: redacted arguments, decision, outcome and duration.
- [ ] Export CSV writes a file (not tested: save panel).

**Fixes from the 2026-10-01 review** (not yet checked by hand)
- [ ] A body over 2 MiB, or a 1,000-deep body, is refused without a crash.
- [ ] An Origin on another localhost port gets 403.
- [ ] Malformed, mismatched and unknown-session requests appear in Agent Activity.
- [ ] A client name with combining marks or bidi characters can't paint over the approval panel.
- [ ] A stateless client's production approval lasts 15 minutes; Regenerate Token ends it.
- [ ] Two queued approvals show "2" on the badge, and both rows are in the feed.
- [ ] `close_tab` on a tab with unsaved work asks, and Deny keeps the tab.
- [ ] `open_query_in_builder` is refused while you have unsaved Query Builder text or a running script.
- [ ] A client that disconnects mid-prompt is recorded as Cancelled.
- [ ] Agent Activity updates live, and the client filter "ÉVA" finds "éva".
- [ ] An audit save failure is shown in Settings ▸ Agents.

**Fixes from the 2026-10-01 follow-up review** (not yet checked by hand)
- [ ] 20 agent `open_collection` calls never put away a collection with unrun text, editor changes, a Create Index form, a pending write, or a running query, count or pipeline; once only those are left, the agent gets `app_unavailable`.
- [ ] `show_query`, `show_explain`, `show_document` and `open_pipeline_in_builder` refuse while the user has unrun text, something running or a pending write there.
- [ ] With one widget on a Blocked connection, every dashboard tool is refused; with every connection Blocked, every id says `not_found`.
- [ ] Deleting a dashboard: the prompt names the file and the banner has no Allow; the same for `close_tab`.
- [ ] A stateless client's cancel from a second connection stops its own read, but not another client's request and not a write in progress.
- [ ] Agent Activity: a flood of calls refreshes at most twice a second; bidi and zero-width characters show as ‹U+…›; "Cancelled while running" shows.
- [ ] Over the in-flight budget a request gets 503 and shows as error http503; a connection that sends nothing is closed after 5 s.

**Fixes from the 2026-10-01 residuals review** (not yet checked by hand)
- [ ] With "Sample" chosen for another connection in a team dashboard (or two connections both named "Sample"), `save_dashboard_widget` on Sample is refused; Dashboards.json is unchanged and the team dashboard's widgets still run where they did.
- [ ] `save_dashboard_widget` on a uniquely named connection works and binds nothing (Dashboards.json unchanged).
- [ ] With a dashboard open, add a widget on a Blocked connection to its file outside Bison: `list_dashboards` and the refused `open_dashboard` don't run it, and Bison keeps the old version until Reload.
- [ ] `save_dashboard` titled "Opſ" (or "Strasse" next to "Straße") creates a new file; the existing one is byte-identical.
- [ ] `show_document` on production asks once; Deny opens nothing; after Allow, `show_query` there doesn't ask. `{"$gte": 1}` as `id` is refused without a prompt.
- [ ] Approving `delete_dashboard` doesn't reload the open dashboard or retry a selected one that failed to open.
- [ ] `save_dashboard_widget` with a query on a production connection asks "run queries in Bison on …"; Deny adds nothing; after Allow, another widget there and `show_query` don't ask again. A title-only change, `open_dashboard`, `remove_dashboard_widget` and `delete_dashboard` don't show that prompt.
- [ ] On a widget whose connection name means no connection on this Mac, changing its query (or database, collection, build or limit) is refused; changing its title works, and passing `connection` puts it on that connection.
- [ ] Start editing a widget in dashboard A, then have the agent `open_dashboard` B and then A: A opens without the builder. Open B and then A yourself: the draft is back.
- [ ] Set a dashboard to refresh every minute, change its file outside Bison, then make an agent change on it: the shown version stays "Not run yet" past a minute; Refresh runs it, and after that it refreshes every minute.

**Fixes from the 2026-10-02 full QA** (not yet checked by hand)
- [ ] An agent's delete: the panel's Allow Once is red and arms after a moment; no Allow in the notification.
- [ ] Deleting a dashboard by agent: the file row reads "File"; VoiceOver reads the operation text.
- [ ] Agent Activity durations read like "18.6 s"; the client filter is labelled "Filter by client".
- [ ] `save_dashboard_widget` with `type: "number"` makes a Number widget.
- [ ] An agent's `find` or `$lookup` into `local` or `config` is refused, and `list_databases` doesn't list them.
- [ ] A connection with a wrong password: the agent reads only "Signing in to … failed".
- [ ] Deleting a dashboard by agent when another's title differs only by a look-alike letter: the panel names both files, spelled out.

**Data-safety fixes from the 2026-10-04 review** (not yet checked by hand)
- [ ] With confirmation set to Never, `delete_documents` with `{ "$alwaysTrue": 1 }` is refused.
- [ ] `insert_documents` into a capped collection asks every time (no 15-minute option), with the capped warning.
- [ ] After 6 denials, the client's other waiting prompts disappear.

---

## Across the app (FREE-01, UI-06, NFR-08, NFR-09)

- [ ] On a fresh install (an empty data folder), New Dashboard makes a dashboard that opens, and Settings ▸ Agents has the switch, off; turning it on asks for consent and then listens. Nothing anywhere offers a purchase or a trial (FREE-01).
- [ ] Light, dark, Increase Contrast and Reduce Transparency all look intentional.
- [ ] At 940×600 and at 1200×760 nothing is clipped; long and unicode names truncate with tooltips. Grid columns, the tree's Key column and Settings ▸ Agents show their content whole.
- [ ] Keyboard only: every screen can be reached and used; focus rings are visible; Esc and ⌘. cancel.
- [ ] VoiceOver reads the sidebar, grid headers and cells, tree rows and form controls.
- [ ] Switch the system language to German, Japanese and Arabic (right to left): no clipped labels, placeholders filled, layout mirrors in Arabic.
- [ ] In German, the first connection to a server on the local network asks for access in German (the Info.plist text).
- [ ] Counts agree with 1 in every language you try ("1 document", not "1 documents").

---

## Performance feel (NFR-01…05)

- [ ] Launch to a usable window feels instant (budget: 1 s).
- [ ] The first page of a local collection appears at once (budget: 150 ms).
- [ ] Scrolling 10k rows is smooth.
- [ ] A 16 MB document opens in the tree in about a second.
- [ ] The UI never freezes while a query, export or connection is in progress.

---

## New versions, in the downloaded app (UPD-01…03)

In a Debug build, `BISON_LATEST_VERSION` stands in for the website: `9.9.9` (a newer version), `9.9.9@99.0` (needs a newer macOS), `current`, `error` or `slow`.

- [ ] Without the variable there is no Check for Updates… in the app menu, no Updates section in Settings ▸ General, and no question at any launch.
- [ ] The first launch on an empty data folder asks nothing. The second shows the question in a strip; it returns at each launch until it's answered. Return and Esc don't answer it.
- [ ] Check Daily closes the question, turns the switch in Settings ▸ General on and checks at once. Don't Check closes it and leaves the switch off.
- [ ] `9.9.9`: the strip names both versions. Later closes it; Check for Updates… brings it back, also after the window was closed.
- [ ] `current`, `9.9.9@99.0` and `error`: Check for Updates… says so, in a strip. Try Again checks once more.
- [ ] `slow`: the strip says it is checking, the menu command is disabled, and Cancel closes the strip.
- [ ] With a sheet open and something typed in it, a found version changes nothing in the sheet.
- [ ] At 940×600, in light and dark, in German and in Arabic, with the paused-agent strip above: nothing is cut, and Tab reaches every button.

---

## The disk image (M7)

In a second user account, never in your own: a Release build opens the real data.

- [ ] `Tallhorn.dmg` from the draft release opens, the app copies to Applications, and it launches with no Gatekeeper warning beyond "downloaded from the internet".
- [ ] The question about new versions, a check from the menu, and Download…, which opens the download page in the browser.
- [ ] The Release build ignores the Debug launch hooks (`BISON_QA`, `BISON_TEST_MONGODB_URI`, …).
- [ ] Keychain, SSH key access and the dashboards folder work under the sandbox.
- [ ] Saved secrets survive a relaunch: save a connection with a password and an SSH password, quit and relaunch; the editor shows both and Connect signs in. Edit and save it again, relaunch, same. The agents' token is the same after a relaunch (a connected client keeps working).
- [ ] An SSH tunnel connects in the sandboxed build with a password and with a key file, and `~/.ssh/config` works after choosing it once (also after relaunch).
- [ ] The Acknowledgements window lists every vendored library.

