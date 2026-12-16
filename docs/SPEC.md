# Bison — Product & Functional Specification

Version 0.1 (draft) · 2026-09-28 · Companion docs: [ARCHITECTURE.md](ARCHITECTURE.md), [adr/](adr/)

Requirement IDs (`CONN-03`, `MCP-12`, …) are referenced from the build plan. The milestone tag says when each one ships:
- **[M]** = MVP (early access)
- **[1]** = v1.0 (public launch)
- **[L]** = Later

---

## 0. Decisions assumed

Change any of them and the linked sections change too.

| # | Decision | Affects |
|---|---|---|
| D1 | **Only a direct download:** a sandboxed, notarized disk image on GitHub Releases (ADR 0022) | §8, ARCH §10 |
| D2 | **Driver: libmongoc 2.x + libbson**, wrapped in Swift | ARCH §4 |
| D3 | **MCP ships in the MVP**, including app control | §6 |
| D4 | Per-connection agent levels: **Blocked / Show in app / Read / Read-write** (adds "Show in app" to the brief's Off / Read-only / Read-write) | §6.2 |
| D5 | Agents never get `drop_*`, `rename_collection`, raw `runCommand` or user/role admin in v1 | §6.4 |
| D6 | Writes by agents always need **native confirmation** on production connections. On other connections, confirmation is configurable and on by default | §6.5 |
| D7 | Minimum MongoDB server **4.4** (libmongoc is dropping 4.2). Tested on 4.4 and 6.0–8.x | §7 |
| D8 | **Free and open source (Apache 2.0), every feature included** (ADR 0020). | §8 |
| D9 | No AI model built into the app. MCP is the AI story. Natural-language queries come later, if ever | — |
| D10 | No crash reporter of Bison's own and no analytics: crash reports reach the developer only through macOS's opt-in "Share with app developers" (changed 2026-10-02; the Sentry plan is dropped) | ARCH §11 |

---

## 1. Product summary

Bison is a fast, native macOS client for MongoDB. It lets developers do four things:

1. Connect to any deployment: local, Atlas, or behind SSH or corporate TLS.
2. Browse and edit data without losing BSON type fidelity.
3. Build queries and aggregation pipelines and find out why they are slow.
4. Let AI agents query, and show results in Bison, with enforced permissions, confirmations and an audit trail.

**Target users**
- Backend and full-stack developers on a Mac who use MongoDB daily.
- Tech leads and devops people who inspect production.
- Developers using coding agents (Claude Code, Cursor and others) who want their agent to use their databases safely.

**Positioning**
- A serious MongoDB client that is free and open source.
- Fully native, and fast on large data.
- The only one with a permissioned, auditable agent gateway included.

**Not in scope for v1**
- Windows or Linux.
- Other databases (they belong to other suite apps).
- Atlas administration.
- Data compare/sync.
- SQL→MQL.
- A full mongosh.

---

## 2. Concepts and glossary

| Term | Meaning |
|---|---|
| **Connection** | A saved profile: URI/hosts, auth, TLS, SSH, options, color, folder, flags. Secrets live in the Keychain. |
| **Production flag** | A connection flag. It shows a red environment bar, confirms every write and caps agent access. |
| **Workspace window** | A window bound to one connection. It contains the sidebar and a tab strip. |
| **Tab** | One working surface inside a window: Collection, Aggregation, Script, Document, Explain, Schema or Indexes. |
| **Agent** | An MCP client process (Claude Code, Cursor, …) that talks to Bison through `bison-mcp`. |
| **Agent level** | Per connection: Blocked, Show in app, Read or Read-write. |
| **Audit log** | An append-only record of every agent request and the decision made on it. |

---

## 3. Connections

| ID | Requirement | Tag |
|---|---|---|
| CONN-01 | Create a connection by pasting a `mongodb://` or `mongodb+srv://` URI. Parse it into the form. Edits in the form rewrite the URI both ways, so the two stay in sync. | M |
| CONN-02 | Form fields: name, hosts (list), SRV toggle, replica set, `authSource`, username, password, auth mechanism, read preference, `directConnection`, app name, timeouts, extra options (key/value). Other Options keeps unchanged values exactly as written (masked secrets stay masked), and an option repeated there is refused. `maxPoolSize` is ignored: Bison sizes the pool itself (three workers plus up to five scripts or exports at once). | M |
| CONN-03 | SCRAM-SHA-1 and SCRAM-SHA-256 authentication. | M |
| CONN-04 | TLS options: on/off, CA file, client certificate file, allow invalid certificates, allow invalid hostnames. The system trust store is used by default (roots marked Never Trust are left out). Files are chosen in a file panel and kept with a security-scoped bookmark saved with the connection: Bison opens them only while connected, follows a moved file and saves its new path, and explains a missing or unreadable file by name. Boolean options are read as libmongoc 2.5.5 reads them (`1`, `yes`, `y`, `t` = true; `0`, `-1`, `no`, `n`, `f` = false); any other value is refused, and `ssl…` spellings count as their `tls…` option. | M |
| CONN-05 | "Test connection": resolve (SRV), connect, authenticate, run `hello`. Each step shows pass/fail and timing, plus human-readable fixes for common Atlas failures (IP access list, SRV DNS, TLS, auth DB). TLS failures name their cause (the server doesn't use TLS, a certificate for another host, an untrusted CA, an expired certificate, a client certificate or CA file that can't be loaded), and a refused sign-in under a forced `authMechanism` says so; connecting from the sidebar explains failures the same way. Results dim ("These results are for the settings before your changes") once the connection string, password, files or SSH settings change. Options libmongoc doesn't read are pointed out in the editor ("connecting ignores it. Did you mean …?"). A connect in progress shows its elapsed time and Cancel. | M |
| CONN-06 | Passwords, key passphrases and client keys are stored in the Keychain (data-protection keychain). They never go into the connection store, logs, exports or the MCP. Secret connection-string options (`tlsCertificateKeyFilePassword`, `authMechanismProperties` with an AWS session token) are treated like the password: stored in the Keychain and shown as `********`. Release builds use the data-protection keychain only, and never take a secret from the login keychain, where any program can put one. Test Connection and Duplicate use the saved values of masked secret options, and a duplicate stores its own copies. A save writes the Keychain first and the row last; if any step fails, the Keychain is put back as it was. | M |
| CONN-07 | SSH tunnel: host, port, user; password or private key file (+ passphrase); ssh-agent (including 1Password/Secretive). Uses the system `ssh` binary, so `~/.ssh/config` works. Local port forwarding is automatic. Superseded by CONN-16 (the sandbox has no system `ssh`). | Deferred (Direct) |
| CONN-08 | Folders, color, and a production flag. Production shows a red bar in every window and tab, and write confirmations cannot be turned off. | M |
| CONN-09 | Import and export connections as JSON without secrets, and import from Compass exported connections. | 1 |
| CONN-10 | X.509 client certificate authentication, and TLS client certificates. (The TLS section's client certificate file row ships early, with CONN-04's bookmarks.) | 1 |
| CONN-11 | MONGODB-OIDC through a browser flow, MONGODB-AWS, and PLAIN (LDAP). | 1 |
| CONN-12 | An SSH jump host (ProxyJump) UI, and picking a host from `~/.ssh/config`. | 1 |
| CONN-13 | Touch ID is required to open production connections (per-connection option). | 1 |
| CONN-14 | Kerberos (GSSAPI). | L |
| CONN-15 | SOCKS5 proxy. | L |
| CONN-16 | Built-in SSH client (libssh2, ADR 0016), in the connection editor's SSH section: server, port (22), user, and a password or a private key file with an optional passphrase; optionally a `~/.ssh/config` whose `Host` alias supplies `HostName`, `User` and `Port` for whatever the form leaves empty. The key and config files are read through security-scoped bookmarks the user grants once (Choose… opens in `~/.ssh`); the password and passphrase live only in the Keychain, are deleted with the connection and copied by Duplicate. **Host keys:** the first connection to a server shows its key type and SHA-256 fingerprint and waits for Trust and Connect (no key is ever used unverified), but only on a connect the user starts in Bison (the sidebar, Test Connection, the Query Builder, a widget builder they opened or acted in, a dashboard they selected or refreshed by hand). Agents (their tools, the policy checks before them and whatever either sets off in the app), `tallhorn://` links (`open`, and a `query` or `pipeline` prefill even after the user confirms its text), a dashboard's own refresh (its interval, or its file changing) and a dashboard an agent selected (also when Reload or Try Again opens it later) never ask: they fail at once with "Connect to “X” from the sidebar to check its SSH server's key." A widget builder the user didn't open (one an agent's action brought back) doesn't connect until the user chooses a connection, database or collection, or Run on, in it. Each question shows where it was asked (the main window; the connection editor, for its own test; the widget builder's sheet), is withdrawn when that goes away, and never makes Trust the default. The trusted key is saved with the connection for that server and port; a question about another server or port names the one trusted before; a saved key that can't be read fails closed until it's forgotten. A different key later fails closed with "SSH host key has changed"; the user replaces it deliberately by choosing Forget in Edit Connection ▸ SSH and checking the new key at the next connection. **Through the tunnel** MongoDB is reached at `127.0.0.1:<local port>` (only Bison can use that port: a connection from any other app or user on the Mac is closed before anything is forwarded), forwarded to the connection string's **first host** as the SSH server sees it, with `directConnection=true` and without `replicaSet` (other replica set members aren't used; `loadBalanced=true` is kept instead of `directConnection`). The SSH section says so before connecting when there are several hosts. `mongodb+srv` URIs and socket files can't go through a tunnel: the editor refuses them and won't save or test. TLS through a tunnel checks the certificate against 127.0.0.1; the SSH section explains this and offers Allow Invalid Host Names, which it never turns on by itself. **Lifecycle:** opening the connection starts the tunnel first; disconnecting, editing how it connects, deleting it, or the tunnel giving up close the client first and then the tunnel. A dropped tunnel restarts on the same local port after 1, 2, 5, 10, 30 and 30 s (the sidebar shows it reconnecting); the delays start over only once the tunnel has stayed up for a minute, so one that keeps dropping right after each restart gives up. Restarts present the trusted key or fail closed; a changed key or refused credentials end it at once. Test Connection shows SSH Server, SSH Host Key, SSH Sign-In and SSH Tunnel steps before MongoDB's, never leaves one running (a later failure marks earlier steps passed; a cancelled test marks the rest Not reached), always ends with a failed step when it can't go on (SSH Server when tunnels aren't available or a key or config file can't be opened), and closes every MongoDB pool it opened before the tunnel frees its port, whether it completes or is cancelled (Cancel, Save, closing the editor, Test again); a cancelled test opens nothing more. With a config file chosen, the SSH section notes lines Bison doesn't follow (Include, Match, HostKeyAlias, CanonicalizeHostname, AddressFamily, BindAddress, BindInterface) and a server that isn't one of its `Host` entries (looked up as a host name); notes never block connecting. Agents never read anything of the SSH layer (MCP-36). ssh-agent (including 1Password/Secretive), ProxyJump and ProxyCommand aren't available in the sandbox, and the UI says so; a config alias that needs a jump host is refused with that explanation. | M |
| CONN-17 | Read-only connection toggle: Bison refuses all writes from both the UI and agents. | M |

## 4. Workspace UI

### 4.1 Window layout

```
┌───────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  users                                                         [+] │  ← toolbar: collection title
├──────────────┬────────────────────────────────────────────────────────────┤
│ Recents      │ Filter  { status: "active" }                    ▶ Run  ⌘↩   │
│   orders     │ Project { }   Sort { createdAt: -1 }   Limit 50              │
│ ▾ shop       │ ┌───────────────────────────────────────────────────────────┐│
│   ▾ users    │ │ _id        │ email        │ createdAt  │ plan │ …         ││  ← grid / tree / JSON
│      Documents│ │ 64f…a1     │ a@x.io       │ 2026-09-…  │ pro  │           ││
│      Aggregation└───────────────────────────────────────────────────────────┘│
│      Indexes │ 1–50 of ~1.2M  ◀ ▶   Table│Tree│JSON   ⏱ 18 ms   🤖           │  ← status bar
└──────────────┴────────────────────────────────────────────────────────────┘
```

| ID | Requirement | Tag |
|---|---|---|
| UI-01 | One main window: a native sidebar with **all saved connections**, and a detail pane for the selection. Opening (expanding) a connection connects and shows what's inside. More windows (⌘⇧N, each with its own selection) come later. | M |
| UI-02 | The sidebar is a tree: connection → databases → collections (views and time-series collections have their own icons). Expanding a connection connects and lists databases; expanding a database lists its collections; both load lazily and are cached until refreshed. Each connection shows its state (connecting, connected, failed with the reason and Retry, and connected but unreachable: an orange warning while no server can take reads, from libmongoc's topology events) and environment badge, and has a context menu (Connect / Refresh / Disconnect, which reads Cancel Connecting while it connects). Database rows offer Show Overview, Refresh Collections and Copy Name; collection rows open a section and copy the name. A filter field at the sidebar's foot narrows connections, databases and loaded collections (Escape clears it). Selecting a collection from elsewhere (Recents, agents, links) opens its connection and database rows, never connecting. Sizes and estimated counts arrive with M3. Refresh reloads the databases and the overview statistics; each collection keeps its state. While filtering, only databases whose collections are loaded open. Disconnecting or editing a connection stops an attempt in progress. | M |
| UI-03 | No in-app tabs (changed 2026-09-29). Each collection keeps its working state (section, query text, pipeline; results are not kept) for the 20 most recently visited collections, restored when it's chosen again in the sidebar and on relaunch. Each collection has **Documents / Aggregation / Indexes** rows under it in the sidebar, and a **Recents** section at the top of the sidebar lists the last 8 collections. The window title is the collection name. ⌘W closes the window. A collection with unsaved work (unrun query or pipeline text, editor changes, a Create Index form, a pending write) or a running query, count or pipeline is never put away: the user's own navigation may keep more than 20; an agent's open is refused. | M |
| UI-04 | Command palette (⌘K): jump to a collection, open a recent query, run commands. | 1 |
| UI-05 | With no connections, the detail pane shows an empty state with "New Connection…"; the toolbar and ⌘N always offer New Connection. Folders arrive with M2. | M |
| UI-06 | Light and dark mode, the system accent color, and full keyboard navigation. VoiceOver labels on grid and tree. Tab from the sidebar moves into the pane on screen (a collection's filter or pipeline, the Query Builder's editor, an overview's filter); the Query menu has Go to Query (⌘L), Go to Results (⌥⌘L) and Go to Sidebar (⇧⌘L), with Run, Cancel, Count, paging, Insert, Explain, Export, Copy As, the views (⌘1–3) and History (⌘Y) for the pane on screen. Tab and ⇧Tab move between the query bar's fields. Where the pane has nothing to focus (Indexes, a dashboard, a connection that isn't open), Tab goes on to the sidebar's own controls. | M |
| UI-07 | Agents status button (a robot at the trailing end of the status bars, tinted by what agents may do; changed from a toolbar item in M6). Shows live agent activity (last N calls), a pending-approval badge with the count, and a link to the audit log. | M |
| UI-08 | Selecting a database shows its **collection overview**: a sortable table with Name (kind icon), Documents, Data Size, Storage Size (tooltip: free space), Avg. Document, Indexes, Index Size, and Properties badges (View → source, Time Series, Capped, Clustered, TTL (a time-series expiry or a TTL index, read from the indexes beside `$collStats`), Validation, Encrypted, Collation, Pre/Post Images, Read-Only, Sharded (from the cluster's `config.collections`, so a collection still on one shard counts; data on several shards when the catalog can't be read); each explained in a tooltip). The header title is the collection count ("12 collections"); the subtitle sums the database from `dbStats` ("2 views · 1.2M documents · 340 MB data · 96 MB storage · …", indexes apart, plus the volume when not sharded), and is left out for an empty database. Collections list first; statistics follow via `$collStats` four at a time (maxTimeMS 5 s), cancelled on leaving and resumed on return. Views and time-series bucket counts show "–" (unknown), never 0; every dash reads "Not available" to VoiceOver with its reason as the tooltip. A refused privilege (code 13) stops further requests and says so once; one failing collection keeps its row with a dash and a tooltip. Filter by name, Refresh, double-click to open; the row menu opens a section, copies names and refreshes one row. Refresh restarts the load in the overview's own task (cancelled on leaving, never two at once). | M |
| UI-09 | Selecting a connected connection shows its **databases overview**: a sortable table with Name (system databases dimmed), Size on Disk, Collections (what `listCollections` lists: time series in, views and `system.*` out, as the database overview counts; the tooltip adds the views; `dbStats`' count only when listing fails), Documents, Data Size, Storage Size, Indexes and Index Size. The header title is "N databases"; the subtitle has the total on disk, the document total once every database has answered, and the host. Totals come from `dbStats` per database, four at a time (maxTimeMS 5 s), cancelled on leaving; a refusal on `admin`, `config` or `local` marks that row only, a refusal on a user database stops further requests and says so once, and refused system databases count as answered for the document total. Refresh restarts the load in the overview's own task (cancelled on leaving, never two at once). Filter, Refresh, double-click (or the row menu) opens the database; the row menu copies names. Disconnected, connecting and failed connections keep the Connect / Try Again pane. | M |

### 4.2 Documents view (Collection tab)

| ID | Requirement | Tag |
|---|---|---|
| DOC-01 | **Table view.** Virtualized grid. Columns come from the union of keys in the current page, with `_id` first. Nested objects and arrays show as `{3 fields}` / `[12]` chips; clicking one opens it in the tree view, expanded and selected. Columns can be resized, reordered, hidden (header menu, with Show All Columns) and pinned (frozen on the left while scrolling sideways); hidden, pinned, reordered and resized columns are kept per connection and collection. An inline edit in progress is abandoned, never saved into another row, when the page reloads. | M |
| DOC-02 | **Tree view.** Expandable key / value / type rows. Children are built lazily. Arrays over 500 items are paged ("Show 500 more"). | M |
| DOC-03 | **JSON view.** Read-only EJSON with a relaxed/canonical switch and syntax highlighting. Documents over 1 MB are folded by default. | M |
| DOC-04 | **Pagination.** Page size 20/50/100/500. Prev/next. "Jump to page" for small skips. When the sort is on `_id` alone (or none), paging uses keyset ranges (`_id > last`) rather than a deep `skip`; any other sort pages with `skip`, indexed or not, because a keyset over other fields isn't safe (multikey fields sort by their least or greatest element, missing and null sort together, mixed types need type brackets). Keyset paging covers mixed `_id` types (the later type brackets are included); with a collation, pages use `skip`. Go to Page… (the page-size menu) reads any page with a skip, checked against the page count from the estimate, a Count or the query's limit; without one, a page past the end leaves the view where it was. After an edit or a delete, the page on screen reloads, not page 1. | M |
| DOC-05 | **Counts.** Estimated count by default for an empty filter. For a filtered query, "Count" is an explicit action that can be cancelled and times out after 30 s. Count runs under the query's collation. | M |
| DOC-06 | Copy selected rows or cells as JSON, EJSON, shell syntax or TSV, from every grid (documents, aggregation, Query Builder, dashboard tables), always with exact values, never the cells' truncated previews. Click a cell to focus it: ⌘C copies that cell (shell syntax), its context menu copies it as JSON, EJSON, shell syntax or TSV, and Esc returns ⌘C to whole rows. JSON is relaxed EJSON (readable, not type-exact); EJSON is the exact form; doubles print in their shortest round-trip form. TSV text starting like a spreadsheet formula (`=`, `+`, `-`, `@`, tab, CR) gets a leading `'`. | M |
| DOC-07 | Click an ObjectId value → "Find this _id in…" (the current database, all collections). | 1 |
| DOC-08 | Very large documents (>4 MB): open in the tree view, with the value preview truncated at 256 chars. | M |
| DOC-09 | Query cancel button. Queries, writes (editor saves, inline edits, deletes, index drops and hides) and explains carry `maxTimeMS` from Settings (default 60 s), configurable. Index builds carry none (and no socket timeout either; they run on a connection of their own): a build takes as long as the collection needs, and an interrupted `createIndexes` fails however far it got. A cancelled write that hasn't reached the server yet (queued behind another operation, or still choosing a server) is never sent. A write cancelled, timed out or cut off after it was sent says what may have happened: a many-document update, delete, insert or `$out`/`$merge` that "some documents may already have been changed" (an insert with how many went in, "at least N" when that isn't certain), a single-document write that it "may or may not have been applied", never only "cancelled" or "took too long". Bison's writes are acknowledged, index changes and `$out`/`$merge` included, and a `writeConcernError` is a failure. A database or collection name containing NUL is refused before anything is sent. | M |

### 4.3 Query bar

| ID | Requirement | Tag |
|---|---|---|
| QRY-01 | Filter, Project, Sort, Collation, Limit and Skip fields. They accept shell syntax, e.g. `ObjectId("…")`, `ISODate("…")`, `NumberDecimal("…")`, `/regex/i`, unquoted keys, and comments. | M |
| QRY-02 | Syntax highlighting, bracket matching, and inline error markers when parsing fails (with position). | M |
| QRY-03 | **Autocomplete.** Query operators; field paths from the sampled schema (with types and how often each is present, "string 100% · in 10% of documents"); BSON constructors; values for small enums (<20 distinct values in the sample), also inside a string value, where the quotes are completed and escaped. Settings ▸ General can turn suggestions off. | M |
| QRY-04 | History per collection: every executed query, searchable (full-text), with re-run and pin. Stored locally. Runs that were cancelled or failed are recorded too, without a duration or count ("Didn't finish"); text that doesn't parse never ran and isn't recorded. ↓ in the search field moves into the list. | M |
| QRY-05 | Saved queries: named, in folders, belonging to one collection on a connection or global (any collection). Saved from and opened in the Query Builder (QRY-09); the text is a builder statement or a script (QRY-10). Stored locally in one JSON file (`SavedQueries.json` in the data directory), not synced or shared. Deleting a connection deletes its saved queries. Agents list, save, run and open them (§6.4). Opening a saved query while the editor holds unsaved text asks first (Replace / Cancel). The open query's name shows in the builder ("— Edited" once changed); saving refuses text that now queries a collection other than the one it's saved for (Save As instead). Saved queries can be renamed and moved to another folder, and deleted after a confirmation. | M |
| QRY-06 | Date and ObjectId macros: `#today`, `#yesterday`, `#last7d`, `#thisMonth`, `#oid(2026-09-01)`. | 1 |
| QRY-07 | Export the query as code: Node, Python, Go, Java, C#, Swift (libmongoc-style) and mongosh. | 1 |
| QRY-09 | **Query Builder.** The first sidebar row opens a query editor with results: pick a connection, database and (optionally) collection; write one read-only mongosh statement (`db.<coll>.find(…)` with `.sort/.skip/.limit/.projection/.collation`, `findOne`, `aggregate`, `countDocuments`/`count`, `distinct`; `db.getCollection("x")` and `db["x"]`; or a bare `{filter}` / `[pipeline]` for the chosen collection); run with ⌘↩ and cancel with ⌘. . Results show as table, tree or JSON with Show More paging, or one number for counts. A single statement runs as a query; anything else runs as a script (QRY-10). Writes, `$out` and `$merge` ask for confirmation through `ConfirmationPolicy` (changed 2026-09-29; they used to be refused), and runs carry `maxTimeMS` and the query defaults from Settings. In single statements `.limit(0)` means no limit; `batchSize()`/`comment()` (and options with only those keys) have no effect; `hint()`, `maxTimeMS()`, `allowDiskUse()` and other options arguments are refused with a reason (the Query Builder runs such text as a script). Whitespace and comments around the method or the statement don't matter. | M |
| QRY-10 | **Scripts in the Query Builder.** Any JavaScript runs (JavaScriptCore, one fresh context per run, on its own thread): variables, functions, loops, classes, `print`/`printjson`/`console.*`, `sleep`, and a mongosh-style `db` across databases (`db.getSiblingDB`) and collections: `find` cursors (`sort/skip/limit/projection/collation/maxTimeMS/pretty`, `toArray/forEach/map/next/hasNext/itcount/count/explain`, iteration), `findOne`, `aggregate` (options `collation`, `allowDiskUse`, `maxTimeMS`, also as cursor methods; `skip()`/`limit()` become stages; stages may be separate arguments; `$out`/`$merge` run once after confirmation), `countDocuments`, `estimatedDocumentCount`, `distinct`, `insertOne/Many`, `updateOne/Many`, `replaceOne`, `deleteOne/Many`, `createIndex`, `dropIndex`, `getIndexes`, `stats`, `getCollectionNames`, and the BSON constructors. Cursors read real server cursors batch by batch. BSON types round-trip exactly (Int64, Decimal128, whole-number doubles, dates, binary, regex options). Every write asks through `ConfirmationPolicy` exactly like the same write from the UI (production confirms every write and asks to type the name for bulk updates and deletes, drops and `$out`/`$merge`; read-only connections: refused), and the first write of each kind (insert, update, replace, delete, create or drop index, `$out`/`$merge`) to each collection in a run always asks, and every TTL index (`expireAfterSeconds`) asks; declining stops the script. Names that can't be what they look like are refused before anything is asked or sent: a NUL anywhere, an empty name, a database name with `/ \ . " $` or a space. Cancelling while a write is in flight warns in the Console and the status that it may still have been applied (and a run that replaces it starts with that warning); lines an abandoned run prints later never reach another run's Console. Drops, renames, `runCommand`, upserts, update pipelines and options Bison can't honour (`arrayFilters`, `writeConcern`, `hint`, …) are refused with a reason. Every call carries the Settings `maxTimeMS`; cancelling kills the server operation. The output pane has **Console** (printed output, each database call up to 200 per run, warnings, errors with their line; the newest 5,000 lines) and **Results** (the last query the script ran, or its final value, with the usual views and paging). Errors underline their line in the editor; ⌘. cancels, even inside a pure-JavaScript loop (the loop itself is abandoned and ends on its own; Bison warns while one is alive and refuses new scripts while three are). A returned array shows its first 1,000 items. Agents never run scripts: MCP tools run single read-only statements only, and list saved scripts without their text. `find`/`findOne` take mongosh's options argument. Each kind of cursor refuses options it can't honour instead of dropping them: `sort`, `filter` or `projection` on an aggregation (add a `$sort`, `$match` or `$project` stage), `allowDiskUse` or `pipeline` on a find, `hint`, `readConcern` and the like on either; `explain()` refuses an aggregation with a collation. A script's final cursor that sets its own `maxTimeMS`, `allowDiskUse` or (aggregation) collation is read by the script (its first 1,000 results, without Show More), because Results can't carry those; a pipeline with `$out`/`$merge` never reaches Results. `countDocuments` and `distinct` take `collation` and `maxTimeMS`; inserts are ordered (`ordered: false` is refused) and sent in batches of at most 100,000 documents or 16 MB, stopping at the first failure and saying how many were inserted. An update without `$` operators, or a replacement with them, is refused before anything is asked or sent. A declined write ends the run even when the script catches it. `ISODate("…")` and `Date("…")` read dates as single statements do (no offset means UTC). Documents keep their key order when written back. A whole-number double (such as 5.0 or -0) reaches a script as a `Double` object and stays a double wherever the script moves or copies it; arithmetic, comparisons (`<`, `>`, `==`), `toFixed`/`toPrecision`/`toExponential`/`toString`/`toLocaleString`, `print` and `JSON.stringify` use its number, but like any object it is truthy even when zero and never `===` a number: `Number(x)` gives the plain number. Numbers a script computes follow mongosh: a whole one in the Int32 range is written as Int32, anything else as a double; `Double(…)`, `NumberInt(…)`/`Int32(…)` and `NumberLong(…)` always write their own type. An error in async code that nothing handles fails the run: a rejected promise made with `Promise` (`new Promise`, `Promise.reject`, `Promise.all`/`race`/`any`/`allSettled`) or by `then`/`catch`/`finally`, and the script's final value when it is a promise. An async function's own promise is checked only as the script's final value (JavaScriptCore lets no script watch it), so an async `main()` called without `await` or `return` hides its errors. Cursor batches hold at most 1,000 documents or 16 MiB of BSON, like mongosh. | M |
| QRY-08 | **Script tab.** A subset of mongosh that runs one statement at a time: `db.coll.find/findOne/aggregate/countDocuments/distinct/insertOne/insertMany/updateOne/updateMany/deleteOne/deleteMany/createIndex`, `db.getCollection()`, `db.runCommand()`. Method chains `.sort().limit().skip().project()` are supported. | 1 |

### 4.4 Editing

| ID | Requirement | Tag |
|---|---|---|
| EDT-01 | **Document editor** (sheet or tab). A typed tree editor: every value has a type menu (String, Int32, Int64, Double, Decimal128, Boolean, Date, ObjectId, Null, Object, Array, Binary/UUID, Timestamp, Regex, MinKey, MaxKey). Values are validated per type. Rows from a projected query, or rows shown while a newer query loads, failed or was cancelled, are read whole by `_id` before editing. Typed values and field names apply on Return, on focus loss and before Save; a parse error shows under its field. | M |
| EDT-02 | A raw EJSON editor mode that switches both ways with the tree mode, validated on switch. The raw text is relaxed EJSON laid out a field per line (nested values stay on one line when they fit), and text that doesn't parse says where ("Line 3, column 11: …"); a top-level array is refused; on switching back, integers keep the width they had in the original document, so a round trip changes nothing and writes nothing. A document that Extended JSON can't show exactly (a field holding an object shaped like a type wrapper, such as `{ "$oid": … }` or `{ "$numberLong": "42" }`, which would read back as that type) doesn't switch to raw mode, and says why: it's edited in the tree. | M |
| EDT-03 | Save shows a **diff preview** and writes `updateOne({_id}, {$set, $unset})` with only the changed paths (field names compare by their UTF-8 bytes). Optionally it adds a concurrency guard: the filter includes the original values of the changed fields (`undefined` and `null` match by type), and if the document changed underneath, the user sees a conflict. A save that must replace the whole document (a reorder, or renaming a field that isn't last) is guarded by the whole original document (`$expr` on `$$ROOT`), or by its changed fields when the document is too large. An update without `$` operators, or a replacement with them, is refused before it reaches the server. Top-level names a path can't address (containing `.`, starting with `$`, or empty) are written by their exact name with an update pipeline (`$replaceWith` with `$mergeObjects`/`$unsetField`, guarded with `$getField`; MongoDB 5.0+), from the editor and inline edits alike; an inline edit never replaces a document. New fields that must keep the order they were added in go the same way with plain names (`$mergeObjects`, an `$unset` stage and a path guard; MongoDB 4.2+). Such field writes write whole top-level fields, so they always carry their guard, whatever the conflict setting, and so does a replace (unguarded, it would revert changes made meanwhile to fields the user never touched). Quitting while an editor holds unsaved changes asks first, however Bison is quit (the menu, the Dock, logging out): Discard and Quit / Cancel. | M |
| EDT-04 | Inline cell edit in the table view for scalar values. Type is preserved (binary data keeps its subtype); changing type needs the editor. An edit committed after a newer page arrived (the table hadn't redrawn yet) writes nothing and says the results changed. | M |
| EDT-05 | Insert a document (from a template of the sampled schema or from blank), duplicate, delete (with confirmation), and bulk delete of the selected rows. A view is read-only: insert, inline edit, duplicate and delete are off, and its documents open locked however they're opened. Row commands (Edit, Duplicate, Delete, double-click, Return) act on the document the table showed: the row clicked while the table shows the page Bison holds, otherwise that document found by its `_id`, never whatever row a reload put in its place; when it's no longer on the page (or, for a view, whose rows may share an `_id`, when the page changed) nothing happens and Bison says so. A document without an `_id` (a view's `$project: { _id: 0 }`, `system.profile`) opens read-only, with no Unlock, and can't be deleted. Rows whose `_id` the projection leaves out, computes (`_id: "$ref"`) or cuts down (`"_id.a": 1`) can't be edited, duplicated or deleted, since their `_id` may name another document. A new document gets its `_id` once, so saving again after a failure whose outcome is unknown can't insert it twice. A confirmation shows the policy's warnings (every document matches, a TTL index) and runs only the write it shows. | M |
| EDT-06 | Bulk update or delete by the current filter. Shows "N documents will be affected" (from a count), then asks for confirmation. On production, the user must type the collection name. | 1 |
| EDT-07 | Undo the last save (restores the previous version from memory for the session). | 1 |
| EDT-08 | Date editing uses a picker (the calendar button next to each date) in local time or UTC, showing both; picking keeps the original's seconds and milliseconds. Int64 and Decimal128 keep exact values (no Double round-trip). | M |

### 4.5 Aggregation

| ID | Requirement | Tag |
|---|---|---|
| AGG-01 | Pipeline editor with a list of stages. Each stage has an operator picker and an editor. Stages can be added, removed, reordered by drag, and enabled or disabled. | M |
| AGG-02 | **Stage preview.** (The per-stage output pane was removed 2026-09-29; the output pane shows only Run results, and each stage shows its preview document count.) The output of each stage runs on a sample (`$limit` N injected after `$match`/at the start, configurable). It is debounced and cancellable. A stage the server refuses shows the server's message under it, and the stages after it show "not run". | M |
| AGG-03 | `$out` / `$merge` never run during preview. A full run with them needs confirmation (on production: typing the name of the collection written to). They stay the last stage: Add Stage inserts before them, and one anywhere else is a stage error. In text mode, Run reads "Run & Write…" when the text writes. After the run, the status names the collection written to. While a run that writes is in progress, Run is off (a second run would stop it partway); cancelling it says the target may hold part of the output. Explain leaves out `$out`/`$merge` ("isn't explained: Explain never writes"), and the driver refuses to explain a pipeline that writes. | M |
| AGG-04 | Run the full pipeline into the results view (grid/tree/JSON), with `allowDiskUse` as an option. | M |
| AGG-05 | Stage templates and inline operator docs. | 1 |
| AGG-06 | Save the pipeline, and export it as code. | 1 |
| AGG-07 | Raw pipeline text mode (whole array), switchable both ways with the stage list. Disabled stages survive the round trip, even while their body doesn't parse. Comments that aren't a commented-out stage can't survive the switch to stages, so the first switch stops and points at one; switching again drops them. | M |

### 4.6 Indexes, explain, schema

| ID | Requirement | Tag |
|---|---|---|
| IDX-01 | Index list: keys, name, unique/sparse/partial/TTL/hidden flags, size, and usage (`$indexStats` ops and since). | M |
| IDX-02 | Create an index with a form (keys and options) or JSON. Drop an index (with confirmation). Hide or unhide an index. On production the confirmation appears over the Create Index form; cancelling the form cancels it, and refusals and server errors show inside the form. A TTL index deletes documents on its own, so it's treated as destructive: the form's TTL takes whole seconds in digits only ("30d", "1.5" or "-1" is an error, never another number) and says the TTL in words ("1 day"); the JSON tab refuses a fractional TTL; creating one always asks, with the warning and a red button, and on production asks to type the collection's name. | M |
| EXP-01 | "Explain" on any find or aggregate. A summary card shows winning plan stage (COLLSCAN/IXSCAN/…), index used, keys examined, docs examined, returned, time, and rejected plans. The raw JSON is also shown. Since 2026-10-04 the card reads top to bottom: a verdict (symbol, headline and up to three reasons), the four numbers with keys and documents examined per document returned, the index as its key fields with their directions (or "no index"), and the plan as a flow of stages, each with its detail, what it returned and examined, its own time (the server's estimate less its inputs'), and sort memory or a spill to disk; per-shard rows on sharded clusters. | M |
| EXP-02 | Visual explain tree (stages as nodes, with per-stage stats). The per-stage stats ship with EXP-01's plan flow, as a list (2026-10-04); the node graph is still to do. | 1 |
| EXP-03 | **Index advisor.** Scans the query history of this collection and flags queries that ran as COLLSCAN or with a poor examined:returned ratio. It suggests a compound index by the ESR rule (Equality, Sort, Range). "Create and re-explain" shows the before and after. | 1 |
| SCH-01 | Schema sampling (`$sample` N=1000 by default): field paths, types with %, % present, example values. Used by autocomplete. | M (internal) / 1 (UI) |
| SCH-02 | Schema tab UI: tree of fields with type bars and value histograms for low-cardinality fields. | 1 |

### 4.7 Import / export

| ID | Requirement | Tag |
|---|---|---|
| IO-01 | Export the current query or the whole collection. Formats: JSON array, NDJSON (both relaxed or canonical EJSON), CSV (choose fields, flatten with dot notation, arrays as JSON). Streams to disk with progress and cancel. Canonical EJSON is the default (exact types). CSV has "Protect against spreadsheet formulas" (on by default): text cells and header names starting with `=`, `+`, `-`, `@`, tab or CR get a leading `'`; numbers are untouched. Keys that contain a dot are escaped in column paths (`a\.b`), so they keep their own column. The export sheet shows the query it applies and offers Matching the Query or Whole Collection. A disconnect stops a running export at once and says so in the window. | M |
| IO-02 | Import JSON, NDJSON or CSV. Preview the first 20 rows. For CSV, infer and override the type of each column. Batch insert (1000 per batch) with progress, cancel, and an error report (continue or stop on error). | 1 |
| IO-03 | Copy a collection to another connection or database. | L |

### 4.8 Settings

Settings has these panes (updated 2026-10-02 after the full QA, F-M1-1):
- **General.** Documents: how collections open (Table, Tree or JSON), documents per page, query time limit (`maxTimeMS`). Editor: data font size, and suggestions while typing (QRY-03). Open collections follow changes at once (the page size at their next Run). In the downloaded app only, Updates: check for new versions once a day, off until the person agrees (UPD-01, UPD-02).
- **Agents (MCP)**: see §6.
- **Privacy.** Bison collects nothing; crash reports reach the developer only through macOS's own "Share with app developers" (D10), with a link to that setting.

The **Help menu** has Bison Help (⌘?, opens `https://tallhorn.app/support`), Privacy Policy (`https://tallhorn.app/privacy`), Terms of Use (`https://tallhorn.app/terms`) and Acknowledgements (2026-10-04; Terms of Use 2026-10-05). The privacy policy and terms of use are also links under the version in Bison ▸ About Bison, in Settings ▸ Privacy, and in the sheet that asks before AI agents are turned on (2026-10-05). The stock Help item only said that help isn't available.

Not in Settings: there's no License pane, because everything is free (FREE-01); no SSH binary (CONN-16 is built in); tab width, a default TLS setting and an Advanced pane (logs, reset) aren't planned.

### 4.9 Dashboards

Dashboards are grids of charts, tables, numbers and notes, like Atlas Charts, built from read-only queries. They are **shareable files**: a team keeps them in a git repository and each person points Bison at their checkout.

| ID | Requirement | Tag |
|---|---|---|
| DSH-01 | **Files.** Each dashboard is one `<name>.dashboard.json` in a Dashboards folder: by default `Dashboards` in Bison's data folder; the user can choose any folder (a git checkout), remembered with a security-scoped bookmark. The file is written for version control: `format`/`version` header, pretty-printed with sorted keys, stable widget ids, no timestamps, and saving an unchanged dashboard doesn't touch the file. Reading is strict: unknown types, newer versions, files over 1 MB, anything but a regular file (symlinks are followed) and a NUL in a field name or label are refused with a message; sizes are clamped (widths, row limits, array indexes to 32 bits, number bins to 10^15, "in the last N" to 1,000,000 units). The sidebar lists the folder's dashboards under the Query Builder row (unreadable files show why; each has Duplicate, Show in Finder and Move to Trash). The toolbar's + menu creates a connection, a dashboard or a query, and opens a dashboards folder; the folder commands (Open Dashboards Folder…, Use Bison's Folder, Show in Finder, Reload) are also in the Dashboard menu and the Dashboards header's context menu. Changes made outside Bison appear on Reload (which re-reads the open dashboard and retries one that couldn't be opened) or when a dashboard is reopened. A save never overwrites a file changed since Bison read it: the change isn't saved, and Bison shows the file's version and says so. | M |
| DSH-02 | **Portable connections.** A widget names its connection by an alias (the connection's name when it was added), never by URI, host, credential or local id. On each Mac the alias resolves to the connection the user chose for it (kept locally in `Dashboards.json`, never in the shared file), else to the only connection with that name (ignoring case). A widget whose alias doesn't resolve asks "Which connection is “alias” on this Mac?". Only the user chooses what an alias means on a Mac: agents never bind one (DSH-07). | M |
| DSH-03 | **Widgets.** Chart (bar, line, area, points, pie; x field, optional y field (default: count rows per x), optional series field), Table (optional column list; the Documents grid), Number (a count's result, a field of the first row, or its first number; optional unit; exact Int64/Decimal128; called `metric` in dashboard files and agent tools, which also accept `number`), and Text (inline markdown; links are removed). Each data widget runs one read-only Query Builder statement (QRY-09) on a database and optional collection, reading at most 1–1,000 rows (default 200). Widgets are 1–4 columns wide on a 4-column grid and small, medium or large. Charts plot at most 1,000 points and say how many rows they skipped. Under the pointer a chart shows what's there: the points at the nearest x stand out (other bars fade, lines and areas get a guide and a dot, a scatter's point grows) with a popover of their label and values, a donut's slice comes forward with its value in the middle, and a heatmap's cell gets the popover (2026-10-05). A Number is centred in its widget, its unit part of it: a symbol such as % smaller and raised, a word smaller after it. | M |
| DSH-04 | **Running.** Opening a dashboard runs its widgets, four at a time, each with `maxTimeMS` from the query defaults and cancellable (Cancel, ⌘.). Refresh (⌘R) re-runs them; a dashboard can refresh every 1, 5 or 15 minutes while it's open. Every widget shows its own loading, error (with Try Again), refused (an invalid or unsafe query, or an incomplete built widget: the reason and Edit Widget…), cancelled (with Run), empty and loaded states, and the bar shows when it was last updated. | M |
| DSH-05 | **Safety.** Shared files are untrusted: writes can't be expressed (the parser refuses them), `$out`/`$merge` and server-side JavaScript (`$where`, `$function`, `$accumulator`) are refused on the widget, and widgets run read-only, on production connections like any other: they load as soon as the dashboard opens (2026-10-05: the "Run on …" go-ahead, once per connection per session, was dropped at the user's request). A query an agent writes on production still asks first (MCP-37). | M |
| DSH-06 | **Editing.** Edit (⌥⌘E) shows the title field, Add Widget (⌥⌘A) and each widget's Move Earlier/Later, Edit… and Remove controls (also in its context menu). The widget editor validates in form order and offers local connection names. Every change saves the file at once and can be undone (⌘Z) while the dashboard is open; closing it, or reloading a version changed on disk, clears its undo history. A dashboard holds at most 50 widgets. The Dashboard menu has New Dashboard (⌥⌘N), Refresh, Edit and Add Widget. | M |
| DSH-07 | **Agents build and change dashboards.** `list_dashboards` lists them; with `id` it returns every widget's settings (source, chart fields, columns, size, position), but only for connections the agent can see, and queries are scrubbed. `save_dashboard` creates one or changes its title and refresh. `save_dashboard_widget` adds a chart, table, number or text widget (to an existing or new dashboard), or changes only the fields passed (including type, connection and position). `remove_dashboard_widget` removes one (the user can undo it in Bison while the dashboard is open). `delete_dashboard` moves the file to the Trash after the user approves it in Bison; the approval names the file and lists the widget titles one per line, and when another dashboard's file name looks the same it names that one too and spells out non-ASCII letters. A new dashboard whose title looks like an existing one's (other scripts' look-alike letters, accents, case) gets a numbered file name. Every connection a call touches must allow Show in app: the widget's current and new connection, and, since changing or showing a dashboard runs it, every widget's connection (open, save with id, save/remove widget, delete). No widget may use a database outside its connection's list (MCP-02). A widget an agent puts on a connection is named by that connection's name, which must already mean that connection on this Mac (the only connection with that name, or the user's choice for it). Agents never change what a name means, so no other widget moves; otherwise the call is refused, naming neither the other connection nor its databases. A widget whose name means no connection here runs nowhere: agents may change its title and layout, but not what it reads (its database, collection, query, build or limit), unless the call also puts it on a connection. A query an agent writes for a production connection asks first (MCP-37). A call acts only on the dashboard as its policy read it: its widgets and the connections they run on, compared byte for byte. If the file or those connections changed in between, the call is refused with `app_unavailable` and nothing opens or runs. If an agent's edit then finds the file changed, Bison shows the file's version (DSH-01) but runs it, on its refresh interval or otherwise, only after the user's Refresh or a call whose policy checked that version. An agent's open never brings back a widget the user was editing; it comes back when the user opens that dashboard. Reading dashboards for agents opens, reloads and runs nothing. A dashboard an agent creates opens as written and never replaces an existing file, even one whose name the file system treats as the same. While agents see no connection, every dashboard id is `not_found` and creating one is refused. Queries get the same checks as `save_query`; a refusal never names a database the agent didn't pass. The dashboard's changes are shown to the user as they happen. | M |
| DSH-08 | **Widget builder.** Widgets are built like Atlas Charts charts, or their query typed (Build / Query; Query → Build restores the build). **Data:** Connection, Database and Collection menus; fields from a sampled schema (1,000 documents; type icons, nesting, presence, search; drag them onto channels or use their menu). **Types:** Bar, Line, Area, Scatter, Donut, Heatmap, Number, Table, Text. **Encode:** channel wells per type (X / Y / Series; Slices / Size; Columns / Rows / Color; Value; Group By / Then By / Values or Columns), each with an Add Field menu; categories bin dates by period (year … hour) or cycle (month of year, day of week, hour of day), numbers by size, and arrays by element, length or index; values are Count, Distinct, Sum, Average, Min or Max (several per chart). **Filter:** cards per field type (sampled-value checklist, range, "in the last N units", date range, contains, exists), all AND-ed. **Options:** sort by category or value, top N, "Other" (for counts and sums only), rows read, number unit. Sensible defaults from field types (dates by month on a line chart, arrays unwound, numbers summed), a suggested title, a debounced live preview and "Show Pipeline" (copy, Edit as Query). The build compiles to a MongoDB 4.4-compatible pipeline (`$match` → `$unwind` → `$group` → `$project` → `$sort` → `$limit`), stored in the dashboard file as a readable `build` object, and agents read and write the same object. A value of a type its binning or array reduction doesn't take gets no category instead of failing the widget. Row names are keys the server keeps flat: path dots show as "›", other dots as "․", and a leading "$" as "＄". | M |

---

## 5. Non-functional requirements

| ID | Requirement |
|---|---|
| NFR-01 | Cold launch to a usable main window in under 1.0 s (M1, release build). |
| NFR-02 | First page (50 docs) of a local collection renders in under 150 ms, and in under 400 ms on Atlas (same region). |
| NFR-03 | The grid scrolls at 60 fps (no frames over 16 ms at P95) with 10k loaded rows × 50 columns. |
| NFR-04 | Memory stays under 400 MB with 10 tabs open and 10k loaded documents in total. A 16 MB document opens in the tree view in under 1 s. |
| NFR-05 | The main thread is never blocked by network, BSON decoding over 1 ms, or disk I/O. Every query can be cancelled. |
| NFR-06 | No secrets in logs, crash reports, exports, the audit log or MCP responses. |
| NFR-07 | Supports macOS 15.0+ on Apple Silicon and Intel (universal binary). |
| NFR-08 | Localization-ready (String Catalogs). English only at launch. |
| NFR-09 | Accessibility: VoiceOver can navigate the grid, tree and forms, and every action is reachable from the keyboard. |
| NFR-10 | Crash-free sessions ≥ 99.5% during early access. |

---

## 6. Agent access (MCP)

### 6.1 Overview

> **ADR 0016:** clients connect over the localhost HTTP transport (MCP-13) while Bison is running. MCP-10/11 and every mention of the helper below are **Deferred (Direct)**. "Verified helper identity" in MCP-21/40 doesn't apply; the client's self-reported name is shown and labelled as unverified.

Bison embeds an MCP server. MCP clients launch `Bison.app/Contents/MacOS/bison-mcp` over stdio. The helper relays requests to the running Bison app over a Unix socket that only code-signed peers can use. Bison launches in the background if it isn't running.

All policy decisions are made **in the app**:
- permissions
- confirmations
- redaction
- limits
- audit

Agents can:
- **query data**, subject to the connection's agent level;
- **control the app**: open connections and collections, show a query or pipeline with its results, show a document, explain plan or schema, list and focus tabs, and read what the user currently has selected.

### 6.2 Permission model

**Global switch:** Settings → Agents → "Allow AI agents to use Bison" (off by default). Turning it on asks first (MCP-01). When it is off, the helper replies to every call with an error that tells the user how to enable it.

**Per-connection agent level** (Connection editor → Agents tab; the default for new connections is **Blocked**):

| Level | Agent can see the connection | Metadata (dbs, collections, indexes, counts, explain stats) | Schema (field names + types) | Document data returned to agent | Show results in Bison (app control) | Writes |
|---|---|---|---|---|---|---|
| **Blocked** | ✗ (not listed) | ✗ | ✗ | ✗ | ✗ | ✗ |
| **Show in app** | ✓ | ✓ | ✓ (no values) | ✗, counts only, bucketed (§6.6) | ✓ | ✗ |
| **Read** | ✓ | ✓ | ✓ | ✓ (redacted, capped) | ✓ | ✗ |
| **Read-write** | ✓ | ✓ | ✓ | ✓ (redacted, capped) | ✓ | ✓ with confirmation policy (§6.5) |

**Additional per-connection controls:**

| ID | Requirement | Tag |
|---|---|---|
| MCP-01 | Global on/off switch, plus the per-connection level as above. Off stops the localhost listener entirely, so configured clients report a connection error; Settings says so (2026-09-30). **Turning it on asks first** (2026-10-04, App Review guideline 5.1.2(i)). A sheet explains that AI apps on the Mac can connect, and that what an agent reads goes to that AI app and may go on to its AI provider. It names what that covers: connection, database and field names, documents and results, what's open or selected in Bison, saved queries and dashboards. It also restates the controls (new connections Blocked, redaction, write approval) and says that agents can save queries and change dashboards without asking. **Allow AI Agents** turns access on and then asks for notification permission (MCP-23), never at launch. Cancel or Escape leaves it off. Turning it off never asks. Agent settings count only as Settings saved them in Bison's own preferences: launch arguments (`-agents.preferences …`) and values found only in another domain, such as the global one, are ignored (security review, 2026-10-04). | M |
| MCP-02 | **Database allowlist:** "All databases" (default) or a selected list, per connection (Connection ▸ Edit ▸ Agents ▸ Databases). Enforced on every `database` argument, on the operation's database, on `$lookup`, `$graphLookup`, `$unionWith`, `$out` and `$merge` targets at any depth (a target that can't be worked out statically is refused), on cursors, tabs and dashboard widgets; `list_databases`, `list_open_tabs` and `list_saved_queries` leave the other databases out. Built 2026-09-30. Names are separated by line breaks or commas; "Only These" with no names can't be saved while agents have access. | 1 |
| MCP-03 | **Redacted fields:** glob patterns on field names (defaults: `*password*`, `*passwd*`, `*secret*`, `*token*`, `*apikey*`, `*api_key*`, `ssn`, `*card*number*`). Values are replaced with `"[redacted]"` after the query runs, so a projection cannot get around it. Type info is kept. | M |
| MCP-04 | Production connections are capped at **Read** for agents: the level menu doesn't offer Read-write on production (decided 2026-09-30; the typed-confirmation unlock is deferred), and every write the cap would allow is still confirmed. | M |
| MCP-05 | A warning in the Agents tab when the level is Read or Show-in-app but the database user has write roles. Checked with `connectionStatus` and `showPrivileges`, so the UI can suggest using a read-only database user. | 1 |
| MCP-06 | Per-collection overrides (hidden / read-only). | L |

### 6.3 Transports and installation

| ID | Requirement | Tag |
|---|---|---|
| MCP-10 | **stdio helper** `bison-mcp`, embedded in the app bundle. It launches Bison hidden if it isn't running (no Dock icon until a window is shown). While the app starts, it answers discovery and tool listing from a static manifest. If Bison cannot start, it returns tool errors rather than exiting. | Deferred (Direct) |
| MCP-11 | Helper ↔ app over a Unix socket in the Team-ID app-group container. Both ends check each other's code signature (audit token + designated requirement with Bison's Team ID). | Deferred (Direct) |
| MCP-12 | Supports the protocol revisions **2026-07-28** (stateless) and **2025-11-25 / 2025-06-18** (initialize-based). Most shipping clients still use the older, initialize-based protocol over stdio: Claude Code only tries 2026-07-28 on stdio with `MCP_PROTOCOL_NEGOTIATION=auto`, and VS Code and Claude Desktop use 2025-06-18. So the legacy path is the **main path in practice**, not a fallback. Neither path relies on elicitation, because many clients don't support it (e.g. Claude Desktop's Code tab and Zed). | M |
| MCP-13 | **Localhost HTTP** transport (the only transport). It runs while Bison is running and agents are enabled. Binds to 127.0.0.1 / ::1 on a configurable port. Left automatic, Bison picks a free port once and asks for the same one at every start, so clients set up with its address keep working across launches and updates; only when another program is listening on that exact address does Bison move to a free one and remember it. That program may have received clients' requests and token, so the move comes with a new token (in place before the new port accepts anything), and Settings ▸ Agents says that clients need setting up again until the user dismisses it. Other start failures keep the port (2026-10-05). Bearer token stored in the Keychain, with Regenerate. Host and Origin are validated (a present Origin must be loopback on Bison's port). Bodies are at most 2 MiB, requests with a valid token may hold at most 8 MiB across connections while they arrive and are decoded (503 and recorded beyond that), bodies of messages other than `tools/call` are at most 64 KiB, a connection must deliver a request with a valid token within 5 s (a request without one is answered and its connection closed; at the connection limit the oldest connection that never showed a valid token makes room), and JSON may nest at most 128 levels. It serves the 2026-07-28 and the legacy (2025-11-25 / 2025-06-18) protocol revisions. | M |
| MCP-14 | **"Connect a client…"** sheet. For each client, one-click install where possible, a copyable snippet otherwise, and a status indicator ("configured" / "not found"). Clients: Claude Code (runs `claude mcp add` or shows the command), Claude Desktop (edits the JSON config after asking), Cursor (deeplink), VS Code (deeplink), Windsurf, Codex CLI (TOML snippet), Zed. *MAS sandbox:* Bison can't read other apps' config files or run `claude`, so config files are updated through **Add to File…** (the user picks the file in an open panel; everything outside Bison's entry is kept byte for byte) or, for a client with no config file yet, **Create File…** (a save panel; an existing file chosen there is merged the same way). Both panels start at the client's documented path in the user's real home folder, not the sandbox container. The file then holds the access token, so a new one is created readable by its owner only (0600, through a dotfiles symlink if there is one), and an existing one loses group and other access, the status ("already set up" / "saved") is shown after that, and Claude Code gets a copyable command. | M (Claude Code, Cursor, VS Code, Claude Desktop) / 1 (rest) |
| MCP-15 | A `tallhorn://` URL scheme for deeplinks from agent output: `tallhorn://open?connection=…&db=…&coll=…`, `tallhorn://query?…` (prefill only, never executes, asks for confirmation), `tallhorn://tab/<id>`. In a newly opened tab, a prefilled query shows "Not Run Yet" until the user runs it. | M |

### 6.4 Tools

Conventions:
- snake_case names.
- `connection` is required on every call (explicit handles, no session state).
- Arguments are validated against the schema and unknown keys are rejected.
- Results carry `structuredContent` plus a text copy.
- Errors are `isError` results whose text starts with a code: `denied`, `not_found`, `invalid_argument`, `timeout`, `query_failed`, `user_rejected`, `app_unavailable`, `limit_exceeded`.

**Data and metadata tools**

| Tool | Args (main) | Min level | Returns | Annotations |
|---|---|---|---|---|
| `list_connections` | – | Show in app | id, name, level, production, connected | readOnly |
| `list_databases` | connection | Show in app | name, sizeOnDisk | readOnly |
| `list_collections` | connection, database | Show in app | name, type, estimatedCount | readOnly |
| `get_schema` | connection, database, collection, sampleSize≤1000 | Show in app | field paths, types, % present. Examples **only at Read+** | readOnly |
| `list_indexes` | connection, database, collection | Show in app | keys (fields in index order), options, usage | readOnly |
| `count` | connection, database, collection, filter | Show in app | exact count at Read+. **Bucketed** at Show in app (§6.6) | readOnly |
| `explain` | connection, database, collection, find \| pipeline | Show in app | plan summary. At Show in app the stats are included, but no sample values | readOnly |
| `find` | connection, database, collection, filter, projection, sort, limit (≤ cap), skip | **Read** | documents (redacted), `truncated`, `next_cursor` | readOnly |
| `aggregate` | connection, database, collection, pipeline, limit | **Read** | documents, `truncated`, `next_cursor`. `$out`/`$merge` are rejected (see write tools) | readOnly |
| `distinct` | connection, database, collection, field, filter | **Read** | values (capped) | readOnly |
| `get_more` | next_cursor | **Read** | next page | readOnly |
| `list_saved_queries` | connection?, database?, collection?, search? | (any visible connection) | the user's saved queries: global ones and those of visible connections, text scrubbed by the redaction rules | readOnly |
| `run_saved_query` | connection, id, database/collection (global queries), limit | **Read** | same as find/aggregate/count/distinct: redacted, capped, `next_cursor`. Other connections' queries are `not_found`; the text goes through the same policy checks (forbidden operators, redaction oracles), and `$out`/`$merge` are refused | readOnly |
| `suggest_indexes` | connection, database, collection, (query) | Show in app | ESR suggestions + reasoning | readOnly · [1] |
| `insert_documents` | connection, database, collection, documents[≤100] | **Read-write** | insertedIds | destructive=false |
| `update_documents` | connection, database, collection, filter (non-empty), update, multi, upsert | **Read-write** | matched, modified, upsertedId | destructive |
| `delete_documents` | connection, database, collection, filter (non-empty), multi | **Read-write** | deleted | destructive |
| `create_index` | connection, database, collection, keys, options | **Read-write** | name | destructive=false · [1] |
| `run_aggregate_write` | pipeline with `$out`/`$merge` | **Read-write** | target, count | destructive · [1] |

**App-control tools.** These act on the UI. Data stays in Bison; the agent gets handles and summaries only.

| Tool | Args | Min level | Behaviour | Returns |
|---|---|---|---|---|
| `open_connection` | connection, activate? | Show in app | Opens (or focuses) a workspace window and connects | window_id, connected |
| `open_collection` | connection, database, collection, view: documents\|aggregation\|indexes, activate? | Show in app | Opens a Collection tab; refused (`app_unavailable`) when opening one more collection would put away one with unsaved work or something running (UI-03) | tab_id |
| `show_query` | connection, database, collection, `find{filter,projection,sort,limit}` \| `pipeline`, execute (default true), activate? | Show in app | Opens a tab with the query filled in (Collection tab, or Aggregation tab for pipelines). If execute=true it runs it and displays the results. Refused (`app_unavailable`) while that collection has text the user hasn't run, a query, count or pipeline running, or a write waiting for confirmation, and when opening one more collection would put away one with unsaved work or something running (UI-03). | tab_id, executed, count (bucketed at Show in app), duration_ms, plan summary. **No documents** |
| `show_document` | connection, database, collection, id (EJSON) | Show in app | Opens the document in the editor tab, read-only until the user unlocks it. Only an exact `_id` is looked up (regex, array and operator ids are refused); refused (`app_unavailable`) while the user has unsaved edits in that collection's editor, text they haven't run, a query, count or pipeline running, or a write waiting for confirmation, and when opening one more collection would put away one with unsaved work or something running (UI-03). On a production connection it asks first, once per client session, like `show_query` (MCP-37) | tab_id, found |
| `show_explain` | same as show_query | Show in app | Opens the Explain view. Refused (`app_unavailable`) while that collection has text the user hasn't run, a query, count or pipeline running, or a write waiting for confirmation, and when opening one more collection would put away one with unsaved work or something running (UI-03). | tab_id, summary |
| `open_pipeline_in_builder` | connection, database, collection, pipeline | Show in app | Opens the Aggregation tab with the stages filled in and previews running. Refused (`app_unavailable`) while that collection has text the user hasn't run, a query, count or pipeline running, or a write waiting for confirmation, and when opening one more collection would put away one with unsaved work or something running (UI-03). | tab_id, stage_count |
| `save_query` | connection, database, collection?, name, folder?, text, global? | Show in app | Saves a read-only Query Builder statement for the collection (or global). Nothing runs; the text is parsed and writes are refused | id, name, scope |
| `list_dashboards` | id? | (any visible connection) | Dashboards (id, title, refresh, widget titles); with `id`, every widget's settings: connection, database, collection, query, chart/x/y/series, columns, field/unit, text, limit, width, height, position. Sources only for connections the agent can see, scrubbed | dashboards |
| `open_dashboard` | id, activate? | Show in app on every connection it uses | Shows the dashboard; its widgets run in Bison (production widgets wait for the user). Refused (`app_unavailable`) when its file or the connections its widgets run on changed since the check | activated. **No data** |
| `save_dashboard` | id?, title?, refresh? (off/1m/5m/15m), activate? | Creating: any visible connection. Changing: Show in app on every connection it uses | Creates a dashboard, or changes its title and refresh, and shows it | dashboard, created |
| `save_dashboard_widget` | dashboard \| new_dashboard, widget? (to change), type, title, connection, database, collection, query \| build (DSH-08), chart/x/y/series, columns, field/unit, text, limit, width, height, position, activate? | Show in app on the widget's current and new connection, and on every connection the dashboard uses; the connection's name must already mean that connection on this Mac; on production, a new or changed query asks first (MCP-37) | Adds a widget, or changes only the fields passed (named by the connection's name); the query gets the same checks as `save_query` | dashboard, widget, created |
| `remove_dashboard_widget` | dashboard, widget, activate? | Show in app on every connection the dashboard uses | Removes the widget (undoable in Bison) | activated |
| `delete_dashboard` | id | Show in app on every connection it uses, **always confirmed** | Moves the file to the Trash; the prompt names the file and is approved in the panel only | deleted |
| `open_query_in_builder` | connection, database, collection?, text \| id (saved query), run?, activate? | Show in app | Opens the Query Builder with the query filled in. With run=true Bison runs it and shows the results (production asks once per session, like `show_query`). Refused (`app_unavailable`) while the user has unsaved Query Builder text or a run or script in progress; it never cancels the user's run | executed, count (bucketed at Show in app), duration_ms. **No documents** |
| `list_open_tabs` | – | (any visible connection) | – | tabs: id, window, connection, ns, kind, title, active |
| `focus_tab` / `close_tab` | tab_id | – | Focus or close the tab. Closing asks the user when the tab has unsaved edits, a write waiting for confirmation or an open Create Index form; without approval the tab stays open | ok |
| `get_current_selection` | – | Show in app | What the user is looking at: connection, namespace, query text, selected `_id`s. Documents are included only if the level is Read+ **and** Settings → Agents → "Share selected documents" is on | selection |

Tool rules:
- The tool list is **the same for every client**, and levels are enforced per call (the spec requires a stable list).
- Stay small by default: the MVP registers **34** tools (including the saved-query, Query Builder and six dashboard tools), above the original 20 target because the app-control set grew; revisit if a client complains. Cursor caps the total at about 40 across all servers, Windsurf at 100 and VS Code at 128. `suggest_indexes`, `create_index` and `run_aggregate_write` are gated behind Settings → Agents → "Advanced tools" and appear via `tools/list_changed`. Codex doesn't honor `list_changed`, so it needs a restart to see them.
- Every tool that declares an `outputSchema` **always** returns `structuredContent`, including on errors (Cursor rejects results that lack it). The full result is also returned as `content` text, because clients differ on which of the two they pass to the model.
- Descriptions are ≤ 2,048 chars (Claude Code truncates beyond that). Server `instructions` must make sense within their first 512 chars (Codex).
- Data tools set `_meta["anthropic/maxResultSizeChars"]` to 200,000, so Claude Code returns results inline instead of saving them to a file.

### 6.5 Confirmation policy (writes)

| ID | Requirement | Tag |
|---|---|---|
| MCP-20 | Confirmation setting: **Always (default)** / Only on production / Never (non-production only). Production connections always confirm. | M |
| MCP-21 | Confirmation is a **native Bison panel**, never only an MCP elicitation. It shows the client name (self-reported) and a verified helper identity; the connection with its env badge; the namespace; the full operation (monospaced); and the **estimated number of affected documents** (from a count run first). Buttons: **Deny** (Esc, or the card's ✕) and **Allow once** (red for a destructive request: agents' deletes, and requests that discard unsaved work or move a file to the Trash; those are approved only in the panel, after a short arming delay). Neither is a default Return button, so Return can't approve by accident. Non-destructive inserts also get "Allow this client for 15 min". The operation text is never truncated (the panel scrolls). Client and agent text is drawn with at most 3 combining marks per character; invisible characters are removed from labels and shown as ‹U+XXXX› in the operation. When it runs, a write is pinned to the `_id`s matching then, never more than the approval counted: a multi-document write is refused when more match, and a single-document write counted at no documents touches none (see MCP-25). An insert into a capped collection (which pushes out its oldest documents), or one whose collection couldn't be checked, always asks, whatever the setting, as a destructive request with that warning, and no timed grant covers it. | M |
| MCP-22 | **Fails closed.** If there is no answer within 120 s, the app quits, the helper disconnects or the request is cancelled, the answer is **deny**. Late answers are ignored. While waiting, progress notifications are sent ("Waiting for approval in Bison…"). Codex CLI gives up on a tool call after 60 s by default, so the generated Codex config sets `tool_timeout_sec = 180`. A stateless client's cancel arrives on another connection: it stops the request only when exactly one in-flight request under that token has that id and the same self-reported client name and version, and never once the call has started changing data (it finishes and is audited). Names are self-reported: a second instance of the same client can still cancel the other's read. | M |
| MCP-23 | The prompt doesn't steal focus: it's a floating, non-activating card in the top-trailing corner of the screen the user is on, like a notification, just below the zone where macOS shows banners (so no banner, Bison's or one posted to impersonate it, covers its title, requester or ✕), above other apps' windows, on all Spaces and over full-screen windows (changed 2026-10-04; it was a titled panel in the middle of the screen). A notification follows as a second channel and reminder when the prompt is still unanswered after 20 s; it offers **Deny** only (approving happens on the card, where the buttons arm first). One prompt shows at a time; identical requests are coalesced. Writes are never coalesced: each write gets its own prompt and its own answer. Prompts that discard something never coalesce. | M |
| MCP-24 | Rate limit: after more than 5 denials in 60 s for one client, that client is auto-denied for 5 minutes and a banner in the main window names the client and when the pause ends, with **Let It Continue** (lifts it) and Dismiss. "One client" means one credential (transport + token + verified identity), never the self-reported name, so renaming doesn't reset the lockout. When a lockout starts, that credential's prompts on screen or waiting are withdrawn (answered `limit_exceeded`, audited as denied by policy), and a call it decided meanwhile neither asks (checked again as its prompt is queued) nor runs. Also a general limit of 120 calls per minute per credential. | M |
| MCP-25 | Agent tools reject an update or delete with an empty filter (`invalid_argument`), and with any filter that matches every document whatever it holds: `{ $alwaysTrue: 1 }`, `$sampleRate` ≥ 1, `$expr` of a truthy constant (`$toBool`, `$literal`, comparisons of constants), `$exists` with any value but false, 0 or null, `_id: { $ne: null }`, `_id` against MinKey/MaxKey, `$nin: []`, `$nor`/`$not` of conditions nothing meets, `$jsonSchema: {}`, and combinations; users are warned about them in the confirmation. No list of forms can be complete, so the data decides too: a multi-document write whose count equals its collection's (counted the same way) asks the user whatever the confirmation setting, as a destructive request saying the filter matches every document, and so does one whose collection can't be counted. Affected documents are capped at 1,000 per call (configurable up to 100k). The count runs first and a write whose count fails is refused (fail closed). When a multi-document write runs, it is pinned to the `_id`s matching then (at most the limit, else `limit_exceeded`), so filters whose matches grow after approval (`$$NOW`, concurrent inserts) stay bounded. The count stops at the limit + 1 (`$limit` before `$group`). An upsert the connection can't run is refused before any count or prompt. Agents' explains, writes and the lookups behind them carry the agents' time limit (MCP-32). | M |

### 6.6 Safety rules

| ID | Rule | Tag |
|---|---|---|
| MCP-30 | `$where`, `$function` and `$accumulator` are always rejected, checked recursively in filters, pipelines and update pipelines. | M |
| MCP-31 | `$out` and `$merge` are rejected in `aggregate` and allowed only through `run_aggregate_write` (Read-write, always confirmed, with the target named). A pipeline with `$out` or `$merge` always asks when an agent sends it, whatever the confirmation setting. | M/1 |
| MCP-32 | **Result caps:** default 50 docs per call (max 500), 1 MB and 40k characters of text per result, `maxTimeMS` 15 s (configurable). Results that are cut off say so and include `next_cursor`. `find` and `aggregate` both stop reading at the byte budget. | M |
| MCP-33 | **Untrusted-data wrapping:** document content is returned inside `<untrusted-data-{random}>` delimiters, with an instruction not to follow directives found inside. | M |
| MCP-34 | Redaction (MCP-03) applies to results **and** to error messages (MongoDB errors can echo values). The guard also refuses `$$ROOT.x`/`$$CURRENT.x`/`$$var.x` paths to redacted fields, `$rename` of a redacted field, and `$jsonSchema` (its regex `patternProperties` are an oracle). | M |
| MCP-35 | **Show-in-app side channel:** counts are returned as buckets (`0`, `1–9`, `10–99`, `100–999`, `1k+`). Calls whose count depends on a filter (`count`, `explain`, `show_query`, `show_document`, `open_query_in_builder` with run, `distinct` with a filter) are rate-limited to 30 per minute per connection. | M |
| MCP-36 | Credentials, URIs and hostnames are never returned. `list_connections` gives ids and names only. Diagnostic stages that report hosts or sessions (`$collStats`, `$indexStats`, `$planCacheStats`, `$currentOp`, `$listSessions`, …) are refused for agents, at any depth. `list_indexes` and `get_schema` refuse `system.*` collections like `find`. MongoDB's own `local` and `config` databases (the oplog, the startup log, shard and mongos hosts) are never listed for agents, and every tool and pipeline target refuses them. Nothing from an SSH tunnel reaches agents: any failure preparing or opening it reads only "The SSH tunnel for “X” couldn't open. The user can see why in Bison.", and an untrusted key "Bison hasn't checked the SSH server key for “X” yet. Ask the user to connect to it in Bison once."; MongoDB errors through a tunnel never name the SSH server. A refused sign-in reads only "Signing in to “X” failed. The user can see why in Bison." (its authentication database and mechanism stay in Bison). Error scrubbing covers the connection string's hosts only. A file the connection string names (its CA file or client certificate) that can't be opened reads only "A file the connection “X” uses (its CA file or client certificate) can't be opened. The user can see why in Bison."; the file's name, path and the system's reason stay in Bison. Any other error text that reaches agents shows a home folder in a path as `~`, never the Mac's user name. | M |
| MCP-37 | App control: no confirmation for navigation. On a **production** connection, the calls that run a query in Bison ask once per client session: "Allow Claude Code to run queries in Bison on prod-cluster?". These are `show_query` with execute=true, `show_explain`, `open_pipeline_in_builder`, `open_query_in_builder` with run=true, `show_document` (its `_id` lookup runs on the server), and `save_dashboard_widget` when it adds a data widget on a production connection or changes where or what one reads there (its connection, database, collection, query, build or limit). One answer covers them all. Dashboards run production widgets without asking (DSH-05), so this question is what keeps a query an agent writes from running there unseen. An `id` that is never looked up (an operator, a regex, an array) is refused without asking. Opening a dashboard, removing a widget and deleting a dashboard don't ask: production widgets there wait for the user (DSH-05). A stateless (2026-07-28) client is allowed for 15 minutes, for that client only; regenerating the token ends every standing approval. The activation limit is 1 per 3 s; bursts reuse the same tab. | M |
| MCP-38 | **Focus:** `activate` defaults to the setting "Bring Bison to front when an agent opens something" (default **on**). If it's off, the tab opens in the background with a notification. Bison is never activated while the user is typing in Bison or an approval panel is open. Activation is **best effort**: since macOS 14, activation is cooperative, so an app can't always bring itself forward. The window is always ordered front on the current Space, a notification is posted, and the tool result includes a `tallhorn://tab/<id>` link as a fallback. The result reports `activated: true/false`. | M |

### 6.7 Audit log

| ID | Requirement | Tag |
|---|---|---|
| MCP-40 | Every request is recorded: timestamp, client (self-reported name and version), verified helper identity, parent process path, connection, namespace, tool, arguments (redacted; filter/pipeline JSON truncated at 4 KB), decision (allowed / confirmed / denied-by-policy / rejected-by-user / timeout / cancelled / interrupted, i.e. cancelled after a change started), documents returned or affected, duration and error code. Document bodies are never logged. Requests the transport refuses (a malformed body, a header mismatch, an unknown session) are recorded too; if a record can't be stored, Settings ▸ Agents shows how many were lost. HTTP-level refusals of requests with a valid token (400, 403, 405, 406, 413, 415, 431, 503) are recorded. Arguments are redacted with the built-in and the user's patterns, refused calls included: `key: value` text, dotted keys, values compared with redacted fields, and build filter values. | M |
| MCP-41 | Audit viewer: a table filtered by client (part of the name, any case in any script), connection, decision and period (last hour, 24 hours, 7 or 30 days), with a Connection column (connection ids Bison doesn't know show "(unverified)"), with row details and CSV export. It updates while open, at most twice a second. Retention is 90 days (configurable). | M |
| MCP-42 | The Agents status button's popover: the live feed of the last 20 calls and the requests waiting for approval. Each row's outcome is part of its VoiceOver label. | M |

### 6.8 Example interaction

> **User → Claude Code:** "Show me failed orders from this week in Bison."

1. `list_connections` → `[{id:"c_prod", name:"prod-cluster", level:"show_in_app", production:true}]`
2. `get_schema(c_prod, shop, orders)` → fields `status: string`, `createdAt: date`, …
3. `show_query(c_prod, shop, orders, find:{filter:{status:"failed", createdAt:{$gte:{$date:"2026-09-22T00:00:00Z"}}}, sort:{createdAt:-1}}, execute:true)`
   - This is production and the client's first query this session, so Bison asks once: "Allow Claude Code to run queries on prod-cluster?"
   - The user clicks Allow.
   - Bison comes to the front, opens a tab and runs the query. The agent receives:
   ```json
   {"tab_id":"t_41","executed":true,"count":"100–999","duration_ms":48,"plan":"IXSCAN {status:1,createdAt:-1}","data_returned":false}
   ```
4. **Claude → user:** "Opened in Bison: 100–999 failed orders this week, using the status/createdAt index."

---

## 7. Compatibility

| Item | Supported |
|---|---|
| macOS | 15.0+ (universal) |
| MongoDB server | 4.4, 5.0, 6.0, 7.0, 8.0+ (standalone, replica set, sharded, Atlas incl. Serverless/Flex, Atlas Local); AWS DocumentDB and Azure Cosmos DB for MongoDB are "best effort" [1] |
| MCP clients | Claude Code, Claude Desktop, Cursor, VS Code (Copilot), Windsurf, Codex CLI, Zed |
| MCP protocol | 2026-07-28, 2025-11-25 (and 2025-06-18 via the legacy path) |

---

## 8. Free, and updates

### 8.1 Everything is free (ADR 0020)

| ID | Requirement | Tag |
|---|---|---|
| FREE-01 | Every feature works in every build without a purchase, trial, account or licence key, and the app contains no purchase code. | M |

### 8.2 Updates (ADR 0021)

Nothing updates a downloaded app, so it can tell its owner that a newer version is out.

| ID | Requirement | Tag |
|---|---|---|
| UPD-01 | The downloaded app tells the person when a newer version exists, by a daily check or from Check for Updates… in the app menu, and opens its page. It never installs anything, and never opens, raises or covers a window to say so. An automatic check that fails or finds nothing says nothing. | M |
| UPD-02 | Nothing is checked before the person agrees: the app asks once, on its second launch, and Settings ▸ General changes the answer. A check sends nothing about them, their Mac or their data: no version, language or cookie. | M |
| UPD-03 | A build from source has no update check: no menu command, no setting, no question and no request. | M |

---

## 9. Out of scope and open items

- Distribution, pricing and updates are decided in ADR 0020, ADR 0021 and ADR 0022.
- MCP Apps (rendering results inside the client) are explicitly deferred. The native app is the display surface.
