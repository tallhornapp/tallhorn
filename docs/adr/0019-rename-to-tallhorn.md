# 0019. Rename the app from Bison to Tallhorn, keeping its identifiers

- Status: Accepted. Its "Unchanged on purpose" list is superseded by 0023, except for code names
- Date: 2026-11-16
- Related: SPEC MCP-14, MCP-15; ARCHITECTURE §15

## Context
"Bison" is a crowded name: GNU Bison owns the word among developers, a bank and a trading app use it, and "Byson: MongoDB
Client" is on the iOS App Store. The name invites mix-ups and can't win a search.

## Decision
- The product is **Tallhorn** (App Store: "Tallhorn: MongoDB Client"). Its website moves
  to **tallhorn.app** (`BisonLinks`: /support, /privacy, /terms).
- The icon becomes an **Alpine ibex** in the same flat four-colour style, horns accented (`AppIcon.icon/Assets/ibex.svg`).
- Everything a person or an agent reads says Tallhorn: UI strings in every language, the bundle and menu name
  (`PRODUCT_NAME`/`CFBundleName` → `Tallhorn.app`), MCP tool text, server name and title, the `appName` sent to
  MongoDB, and the `tallhorn:<tag>` comment on operations.
- `tallhorn://` is the link scheme; `bison://` is still registered and parsed (`BisonURL.legacySchemes`) so links
  saved before the rename open.
- "Connect a Client" names the server `tallhorn`. Writing a client's config file renames an existing `bison` entry
  for the same server in place (`ClientConfigMerger.merge(replacing:)`), so the server isn't listed twice; a `bison`
  entry for another server is left alone.
- **Unchanged on purpose:** the bundle ID `app.usebison` (and `app.usebison.mcp`), and the App Store ID, both
  permanent; keychain services and log subsystems `com.bison.*` (renaming
  orphans saved passwords); the data folder `Application Support/Bison` and `Bison.sqlite`; the `bison.dashboard`
  and `bison.savedQueries` file formats (shared dashboard files keep opening in 1.x); code, module, target and
  scheme names (`BisonKit`, `BisonUI`, scheme `Bison`), and the Debug-only `BISON_*` launch hooks.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| Keep "Bison" | No work | The confusion stays | Doesn't fix the cause |
| A name containing "Mongo" (MongoDeer) | Search | MongoDB's trademark guidelines forbid "Mongo" in product and domain names | Not ours to use |
| New app record and bundle ID | Clean identifiers | Loses ratings, and updates for existing users | Users never see the bundle ID |
| Rename internal code and data paths too | Consistent code | Churn, data migration risk (keychain, SQLite, dashboard files) | No user benefit |

## Consequences
- Snapshot references that render the name need re-recording.
- Docs keep "Bison" where they describe code (module and type names); product-facing docs say Tallhorn.
- Revisit `bison://` and the `bison` legacy server name once few 1.x users remain.
