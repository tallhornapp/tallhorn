# 0023. Name the app's identifiers Tallhorn, before anyone has data under the old ones

- Status: Accepted
- Date: 2026-12-16
- Related: SPEC MCP-14, MCP-15; ARCHITECTURE §7, §10; replaces the "Unchanged on purpose" list of ADR 0019, except for code names

## Context
- ADR 0019 renamed what people read and kept the identifiers: the App Store ties an app's ID to its users and purchases, and renaming Keychain services or the data folder orphans what is saved.
- Tallhorn left the App Store (ADR 0022), and nobody has a copy from there. 1.3.0, the first download, was published the same day, with one download counted: our own check.
- macOS ties the sandbox container, the Keychain group, notification permission and preferences to the app's ID. Once people have data, a new ID means an empty app for all of them.

## Decision
- The app is `app.tallhorn`, after its domain, tallhorn.app. The helper and UI tests follow.
- Keychain services, log subsystems and thread labels are `app.tallhorn.*`. The data folder is `Application Support/Tallhorn` with `Tallhorn.sqlite`. The file formats are `tallhorn.dashboard` and `tallhorn.savedQueries`.
- `bison://` links and the renaming of a client's `bison` server entry go.
- No migration, and no reading of the old names. It ships as 1.4.0.
- The fallback to the login keychain goes: it served builds from before 1.3.0, and under the new names it could only find what another program put there.
- **Code names stay:** modules, types, targets, the scheme and the debug hooks say Bison.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| Keep the old identifiers | No work | A name we don't use in every user's Library, Keychain and dashboards, for good | Never cheaper to change than today |
| Change them and migrate | Keeps 1.3.0's data | 1.4.0 can't read another app's container | Nobody to migrate |
| Rename the code too | One name everywhere | A change to almost every file, for no user benefit | Possible at any time, on its own |

## Consequences
- Whoever installed 1.3.0 starts fresh with 1.4.0. Its release notes say so.
- Apple needs a new App ID and Developer ID profile, and GitHub's `DEVELOPER_ID_PROFILE_BASE64` secret the new profile.
- From 1.4.0 on these names are permanent. Changing one again needs a migration.
