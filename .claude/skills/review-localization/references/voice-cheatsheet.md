# Bison voice cheat sheet

The minimum every review must internalize. For more, read `docs/SPEC.md` and the design section of `CLAUDE.md`.

## Voice in one sentence

**Neutral-polite and precise, like Xcode, Instruments and System Settings.** Short, concrete, calm. The app is a tool; it never sells itself inside the UI.

## Audience

Developers, DBAs and data engineers who know MongoDB. They read copy fast and distrust vagueness. They expect exact terms (ObjectId, pipeline, index), Apple-standard UI verbs, and error messages that say what happened and what to do.

## Register

- **Polite/formal** where the language distinguishes it (Sie, vous, usted, вы, です/ます), unless Apple's macOS convention for that language differs.
- **Apple's localized UI terms, exactly**: Cancel, Done, Open, Save, Delete, Copy, Refresh, Settings, Show/Hide Sidebar, Keychain (Apple's word per language), System Settings.

## Data safety: categorical, never hedged

Bison's promise is that it doesn't surprise you with your data. These statements must read with full certainty in every language:

- Read-only connections: "Bison doesn't change data on read-only connections."
- Production: writes and agent actions on production always ask first; agents are limited to Read there.
- Secrets: "The password is stored in your Keychain, never in the connection string."
- Agents: "Agents can only read on this connection." / "Agents can't read data on this connection."

Never "usually", "should", "tries to", "may". Keep qualifiers that change what's true ("on this connection", "for 5 minutes", "once").

## Destructive actions

Name the operation exactly and keep the object: "Drop Collection", "Drop index %@", "Delete %lld documents". Use MongoDB's own verb in that language (how MongoDB's localized docs say "drop" and "delete"); don't turn "Drop" into a softer "Remove" if the language distinguishes them. Destructive button titles are verbs, never "OK".

## Errors

Human, specific and actionable: what happened, then what to do ("Can't reach %@" + "Check the host name and that the server is running."). Never blame the user. The raw driver message is shown separately; it isn't translated.

## Never translate

Bison, MongoDB, Atlas, Compass, Claude, Claude Desktop, Cursor, VS Code, iCloud, App Store, MCP · `$match` and all operators, `_id`, shell methods, field paths, `mongodb://` · BSON types (ObjectId, Int32, Int64, Double, Decimal128, UUID, BinData, Timestamp, Date, Regex, MinKey, MaxKey) · JSON, EJSON, CSV, NDJSON, TLS, SSH, SRV, URI, UTC · keyboard shortcuts (⌘., ⌘[, ⇧⌘E).

## Translate consistently (one rendering per concept per locale)

database · collection · view · time-series collection · document · field · index · aggregation · pipeline · stage · query · filter (noun) · projection · sort · explain / query plan · connection · deployment · replica set · shard · cluster · read-only · production / staging / development · agent · approval · audit log · dashboard · widget · saved query · Query Builder. Follow the language's developer-tool convention if it keeps a term in English.

## Avoid

| Category | Examples |
|---|---|
| Marketing | powerful, seamless, effortless, blazing-fast, unlock |
| Hedged safety | "usually won't write", "should stay read-only" |
| Vague errors | "Something went wrong" when the source is specific |
| Emojis, extra exclamation marks | none unless the source has them |
| Casual register | du / tu / tú where the software convention is formal |
| English title case | in languages that use sentence case |

## Length budgets

| Slot | Target |
|---|---|
| Table column headers (overview tables, index list) | ≤ 14 chars |
| Toolbar/inline buttons, segmented controls | ≤ 14 chars |
| Sidebar rows, menu items, context-menu items | ≤ 24 chars |
| Sheet and alert titles | ≤ 40 chars, one line |
| Status/summary lines, subtitles | ≤ 60 chars |
| Messages, recovery suggestions, tooltips | ≤ 140 chars |
| Onboarding / explanations (Connect a Client, Agents settings) | flexible, keep paragraph structure |

Flag overflows. If English itself is long for its slot, say so.

## Typography

Single-glyph ellipsis `…` · em dash `—` where the source has one · the language's own quotation marks („…" de, « … » fr with non-breaking spaces, 「…」 ja/zh, “…” en) · French non-breaking space before `: ; ! ?` · keep `\n`.

## Product anchors

- Native macOS app (macOS 15+), free and open source, a direct download. Sandboxed.
- Browses MongoDB: connections → databases → collections → Documents / Aggregation / Indexes; a Query Builder; dashboards stored as shareable files.
- Environments: production connections have a red bar and always confirm writes.
- Built-in MCP server: AI agents (Claude, Cursor, …) query databases under per-connection permission levels (Blocked, Show in App, Read, Read-Write); risky requests show an approval panel; every request is audited.
