---
name: localize
description: Create or update a Bison locale file (app/Localizations/<lang>.json plus SuiteKit's app/Packages/SuiteKit/Localizations/<lang>.json) with natural, idiomatic translations. Pass the language code as the argument (e.g. "de", "fr", "ja", "zh-Hans", "pt-BR", "es"). Fills only missing keys unless asked to redo existing ones. Also covers adding new user-facing strings to the code (the key + defaultValue convention).
---

# Localize Bison

You are translating **Bison**, a native macOS MongoDB client with a built-in MCP server that lets AI agents query databases under per-connection permissions. Users are developers, DBAs and data engineers. The voice is **neutral-polite and precise, like Xcode, Instruments and System Settings**: short, concrete, no marketing. Data-safety statements ("Bison doesn't change data on read-only connections", "The password is stored in your Keychain") must read with the same certainty as the English.

## How strings work in Bison

- **Source of truth:** `app/Localizations/en.json` (app, BisonKit, MongoKit strings) and `app/Packages/SuiteKit/Localizations/en.json` (shared SuiteKit strings, all under the `suite.` domain). Keys are nested objects; code addresses a leaf by its dotted path (`databaseOverview.noCollections`).
- **Other languages** are sibling files with the same name: `app/Localizations/de.json` and `app/Packages/SuiteKit/Localizations/de.json`. Both must exist for a language, mirroring their `en.json` exactly (same keys, no extras).
- **Generated:** `app/Generated/Localizable.xcstrings` is built from the JSON by `app/Tools/BuildStrings` (`make strings`). Never hand-edit it. The app target ships this one catalog; package code looks strings up in the main bundle.
- **Info.plist texts** (permission prompts such as `NSLocalNetworkUsageDescription`) live under `infoPlist.<PlistKey>` in the same JSON; `make strings` writes them to `app/Generated/InfoPlist.xcstrings`. Keep the English equal to the value in `app/project.yml`.
- **Code** always uses a dotted key plus the English default, so tests and previews (which have no catalog) still read English:
  ```swift
  String(localized: "databaseOverview.collectionCount", defaultValue: "^[\(count) collection](inflect: true)")
  Text(String(localized: "mainWindow.noSelection", defaultValue: "No Selection"))
  ```
  Interpolations become format specifiers in the JSON: an `Int` is `%lld`, a `String` (or anything else) `%@`, a `Double` `%lf`.

## Adding or changing a string in code

1. Pick the key: `<area>.<name>`. `<area>` is the feature (the file's type without `View`/`Model`: `databaseOverview`, `queryBar`, `widgetBuilderSheet`); SuiteKit strings use `suite.<area>.<name>`. `<name>` is a short lowerCamel description of the meaning (`noCollections`, `dropCollectionConfirm`), never the English words verbatim when they'd be ambiguous. Use `common.<name>` only for generic, context-free UI words (Cancel, Done, Save, Refresh, Try Again). A word that means different things in different places (Filter as a verb vs a noun, Text as a type vs a view mode) gets separate keys.
2. Write the call with `defaultValue:` (never an English key, never a bare literal in `Text("…")`/`Button("…")` — the check fails on English keys).
3. Add the English to `en.json` under the key, with interpolations as specifiers.
4. `make strings` (regenerates the catalog), then `make strings-check`. The check fails when a key is missing from `en.json`, when the code's `defaultValue` and `en.json` disagree, when a translation's placeholders differ from English, when an English key is left in code, or when the catalog is stale. `app/scripts/test.sh swiftpm` and `all` run it too.
5. Changing English text: change both the `defaultValue` and `en.json` (the check keeps them in sync). If the meaning changed, also delete the key from other languages so it's retranslated (or ask the user).
6. Renaming a key: rename it in code, `en.json` and every other `<lang>.json`.
7. Plurals: English uses automatic grammar agreement, `"^[%lld collection](inflect: true)"`. Keep the `^[…](inflect: true)` wrapper in translations for languages Foundation inflects (de, es, fr, it, pt, and others); for other languages translate the inner text in a count-neutral form and drop nothing else. Foundation only inflects words it knows in that language: an English loanword (German "Collection", Portuguese "view") stays singular ("3 Collection"), and it can over-inflect invariable words (Italian "3 databasi"). For those, drop the wrapper and write a form that's right for any count (`Collections: %lld`, `%lld database`). Languages without inflection (Slavic languages, Arabic, Hebrew, Turkish, Hungarian, Finnish, Greek, Romanian, the Asian languages) always use such forms.

## What stays English (by design)

Localize everything a person reads in Bison's windows, menus, alerts, notifications and tooltips. These stay English on purpose:

- **MCP protocol text:** tool names, descriptions, input schemas, results and error messages sent to AI agents (`BisonMCP`, `MCPCore`, `MCPTransports`, `MCPPolicy`). Agents are the audience, and the audit log stores these verbatim.
- **Raw error details:** the `details` of a `Problem` (driver, OS, libssh2, Keychain, BSON byte-offset messages). They sit under a disclosure for support and search; the title, message and recovery suggestion around them are localized.
- **Logs** (`Logger`), SQL, JSON keys, file names, identifiers (`AXID`), UserDefaults keys.
- **Code shown as code:** MongoDB shell syntax in placeholders and templates (`{ field: 'value' }`, `db.orders.find(…)`), operator and parameter names (filter, sort, projection when they name shell arguments), BSON type names.
- **Debug-only seed data:** demo connections, the sample catalog and demo dashboards (Debug builds only).

`make strings-types` rebuilds with string extraction and checks every string the compiler sees against `en.json`, including each placeholder's type (`%lld` vs `%@`), which the faster `make strings-check` can't see. Run it after adding strings with interpolations.

## Translating a language

The argument is a language code. Bison ships the 35 app localizations the Mac App Store supports, with macOS's own codes: `ar`, `ca`, `cs`, `da`, `de`, `el`, `es`, `es-419` (Spanish, Latin America: macOS uses this, not the App Store's `es-MX`), `fi`, `fr`, `fr-CA`, `he`, `hi`, `hr`, `hu`, `id`, `it`, `ja`, `ko`, `ms`, `nb` (Norwegian Bokmål: macOS uses `nb`, not `no`), `nl`, `pl`, `pt-BR`, `pt-PT`, `ro`, `ru`, `sk`, `sv`, `th`, `tr`, `uk`, `vi`, `zh-Hans`, `zh-Hant`.

1. Read both `en.json` files.
2. Read both `<lang>.json` files if they exist. You're filling in **missing** keys and keeping existing translations (a human or earlier run chose them). Remove keys English no longer has.
3. Translate every missing string (quality bar below). For keys whose meaning isn't obvious from the English, find the call site first: `grep -rn '"<key>"' app/Apps/Bison app/Packages/*/Sources`, and read the surrounding view.
4. Write both files with the **exact same nested hierarchy and key order as the English files**: UTF-8, 2-space indent, trailing newline, no comments.
5. Validate: `app/scripts/l10n-validate.py <lang>`. It checks both files for valid JSON, missing and stale keys, and placeholders (type and argument order) against English, without touching the shared catalog, so it's safe while other languages are being written. Fix everything it reports and rerun until it prints `0 problems`.
6. If you're the only agent translating right now, run `make strings` and `make strings-check` (placeholder errors are fatal: fix them). When several languages are being translated in parallel, don't run them — they rewrite the same catalog; the orchestrator runs them once at the end.

Large languages have ~1,300 strings. Work area by area (top-level keys) and write as you go so an interruption doesn't lose everything.

## Research before translating

- How does Apple translate the same UI verbs on macOS in this language (Cancel, Done, Open, Save, Delete, Refresh, Copy, Show/Hide Sidebar, Settings…)? Use those exact words.
- How do this language's developer tools (Xcode's localization, MongoDB Compass, JetBrains DataGrip, TablePlus) and MongoDB's own localized docs render database terms? Many languages keep some terms in English. Follow established usage over literal translation.
- Formal or informal? **Use the polite/formal form** (Sie, vous, usted, вы, です/ます) unless Apple's macOS software convention for the language differs.
- If unsure about a term, check Apple's terminology (the Apple Localization Terms Glossary / applelocalization.com), the Microsoft Language Portal, or WebSearch how established tools translate it.

## Glossary: never translate

- Product and brand names: **Tallhorn** (the app; formerly Bison, which code identifiers still use), **MongoDB**, **Atlas**, **Compass**, **Claude**, **Claude Desktop**, **Cursor**, **VS Code**, **Keychain** where Apple keeps it (Apple translates "Keychain" in some languages — use Apple's word, e.g. "Schlüsselbund" in German), **iCloud**, **App Store**, **MCP**.
- MongoDB syntax and identifiers: `$match`, `$group`, `_id`, `find`, `aggregate`, `mongodb://`, `mongodb+srv://`, operator names, shell method names, field paths.
- BSON type names: ObjectId, Int32, Int64, Double, Decimal128, UUID, BinData, Timestamp, Date, Regex, MinKey, MaxKey, DBRef.
- Protocols and formats: JSON, EJSON, CSV, NDJSON, TLS, SSH, SRV, URI, UTC, SQL.
- Keyboard shortcuts and symbols: `⌘.`, `⌘[`, `⇧⌘E`. Keep them exactly.

## Glossary: translate consistently (decide once per language, then reuse)

database · collection · view (a MongoDB view) · time-series collection · document · field · index · aggregation · pipeline · stage · query · filter (noun) · projection · sort · explain / query plan · connection · deployment · replica set · shard · cluster · read-only · production / staging / development (environments) · agent · approval · audit log · dashboard · widget · saved query · Query Builder.

If the language's developer community normally leaves a term in English (for example "Pipeline" or "Collection" in German developer tools), follow that. Consistency within the language matters more than the choice.

## Quality bar

- **Native, not translated.** A native-speaking developer shouldn't be able to tell.
- **Apple terms** for system verbs and settings, exactly.
- **Length.** Buttons, column headers, sidebar rows and menu items stay short. Column headers in the overview tables are ≤ 14 characters where possible. Titles and messages can flex.
- **Placeholders verbatim**: `%@`, `%lld`, `%lf`, positional `%1$@`. Reorder with positional specifiers when grammar needs it (`%2$@ … %1$lld`). Never drop or add one. `%%` is a literal percent sign.
- **Keep** `\n` line breaks, `…` (single glyph), `—`, typographic quotes (use the language's own: „…" de, « … » fr with non-breaking spaces, 「…」 ja/zh), `^[…](inflect: true)` wrappers, and Markdown.
- **Title Case** is English-only: use each language's own capitalization (German capitalizes nouns; French, Spanish and Italian use sentence case for buttons and titles).
- **Data safety lands.** "Bison doesn't change data on read-only connections", "Production connections always confirm", "The password is stored in your Keychain, never in the connection string", "Agents can only read on this connection": categorical in every language. Never "usually", "should", "tries to".
- **Destructive actions** name the action precisely: "Drop Collection", "Delete 3 documents". Don't soften "Drop" into "Remove" if the language distinguishes them; match how MongoDB's docs in that language say it.
- **Errors** stay human and actionable ("Can't reach cluster0.mongodb.net — check your IP access list"), never blame the user.
- No emojis, no exclamation marks the English doesn't have, no marketing words.

## Report

In 2–3 sentences: the language, the number of keys written, and the 3–5 terms or strings you were least sure about (for a native reviewer). Suggest `review-localization <lang>` for a quality pass.
