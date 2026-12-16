# Source-string reference

The canonical spec for strings in `app/Localizations/*.json` and `app/Packages/SuiteKit/Localizations/*.json`. Every review judgment is made against these entries, not against any locale's text.

Entries are **seeded one at a time** when a review meets a key without one (see `SKILL.md` step 3). Once seeded, an entry is locked unless the user asks to re-seed it.

> **Status:** only the anchor strings below are seeded: data safety, agent permissions, secrets, destructive confirmations and the database overview. Everything else is seeded on first review.

---

## How to seed an entry

1. Read the English from `en.json` (address the leaf by its dotted key).
2. Find the call site: `grep -rn '"<key>"' app/Apps/Bison app/Packages/*/Sources`. Read the surrounding view or model.
3. Fill in the required fields; add the rich fields only for tricky strings (data safety, destructive, agent approval, errors, empty states).
4. Append the entry under the matching area (top-level key) below, creating the section if needed.
5. Tell the user what you seeded before reviewing.

## Entry template

```markdown
#### `area.key`

- **meaning**: What the string communicates, in one plain sentence.
- **ui_placement**: Where it appears (screen, control, file). One sentence.
- **length_budget**: `flexible`, or a number (`≤ 14 chars`) from the slot table in `voice-cheatsheet.md`.
- **tone**: neutral / instructional / reassuring / warning / clinical.

<!-- Rich fields: only for tricky strings. -->
- **intent**: What the user should understand or do.
- **register**: polite (default) or clinical where precision matters most.
- **must_keep**: Qualifiers or terms a translation may not drop or soften.
- **placeholders**: What each specifier holds.
```

---

## Data safety: read-only and production

#### `readOnlyDatabaseClient.thisConnectionIsRead`

- **meaning**: The operation was refused because the connection is marked read-only.
- **ui_placement**: Title of the problem shown when a write reaches a read-only connection (`ReadOnlyDatabaseClient.swift`, inline error banner).
- **length_budget**: ≤ 40 chars
- **tone**: clinical
- **intent**: The user understands nothing was written, and why.
- **must_keep**: "read-only" as the connection's setting name, matching the Connection editor's toggle label.

#### `readOnlyDatabaseClient.bisonDoesntChangeData`

- **meaning**: Bison never writes to a read-only connection.
- **ui_placement**: Message under the read-only refusal title (`ReadOnlyDatabaseClient.swift`).
- **length_budget**: ≤ 80 chars
- **tone**: reassuring
- **intent**: Certainty that the data is untouched.
- **must_keep**: Categorical ("doesn't", never "usually doesn't"); "Bison" untranslated.

#### `readOnlyDatabaseClient.turnOffReadOnly`

- **meaning**: How to allow edits: switch off the read-only setting in the connection's settings.
- **ui_placement**: Recovery suggestion under the refusal (`ReadOnlyDatabaseClient.swift`).
- **length_budget**: ≤ 100 chars
- **tone**: instructional
- **must_keep**: The quoted setting name must match the Connection editor's “Read-only” toggle exactly, in this locale's quotation marks.

## Agents and permissions

#### `confirmationPolicy.agentsCanOnlyRead`

- **meaning**: On this connection, AI agents are limited to reading; the requested write was refused.
- **ui_placement**: Reason returned to an agent and shown in Agent Activity when it attempts a write (`ConfirmationPolicy.swift`).
- **length_budget**: ≤ 60 chars
- **tone**: clinical
- **must_keep**: Categorical; "on this connection" (the limit is per connection).

#### `confirmationPolicy.agentsCantReadData`

- **meaning**: AI agents have no data access on this connection.
- **ui_placement**: Refusal reason for agent requests on connections set to Blocked or Show in App (`ConfirmationPolicy.swift`).
- **length_budget**: ≤ 60 chars
- **tone**: clinical
- **must_keep**: Categorical; "on this connection".

#### `connectionEditorSheet.productionConnectionsAreLimited`

- **meaning**: For a connection marked production, agents can be given at most Read access.
- **ui_placement**: Footnote under the agent access picker in the Connection editor sheet.
- **length_budget**: ≤ 80 chars
- **tone**: neutral
- **must_keep**: "Read" is the permission level's name and must match that picker item's translation.

#### `suite.approvalPanel.deny`

- **meaning**: Refuse the agent's pending request.
- **ui_placement**: Button in the floating approval panel; bound to Esc; never the default button (`ApprovalPanelModel.swift`).
- **length_budget**: ≤ 14 chars
- **tone**: neutral
- **intent**: A clear, safe choice — the opposite of the Allow buttons beside it.

#### `suite.approvalPanel.allowOnce`

- **meaning**: Let the agent run this one request, then ask again next time.
- **ui_placement**: Button in the approval panel next to Deny (`ApprovalPanelModel.swift`).
- **length_budget**: ≤ 20 chars
- **tone**: neutral
- **must_keep**: "once" — the permission lasts for this single request.

#### `suite.approvalPanel.theClientReportedThis`

- **meaning**: The agent's name is self-reported by the client and can't be verified.
- **ui_placement**: Tooltip on the "Unverified" tag next to the requesting client's name in the approval panel (`ApprovalPanelView.swift`).
- **length_budget**: ≤ 80 chars
- **tone**: warning
- **intent**: The user doesn't trust the name alone when deciding.

## Secrets

#### `connectionEditorSheet.thePasswordIsStored`

- **meaning**: The password is kept in the macOS Keychain and never written into the connection string.
- **ui_placement**: Footnote under the password field in the Connection editor sheet.
- **length_budget**: ≤ 90 chars
- **tone**: reassuring
- **must_keep**: Categorical "never"; "Keychain" in Apple's own word for this language (e.g. German "Schlüsselbund").

## Destructive confirmations

#### `confirmationPolicy.dropCollection`

- **meaning**: The operation about to run drops (permanently deletes) the named collection.
- **ui_placement**: Operation summary in write confirmations and the agent approval panel (`ConfirmationPolicy.swift`).
- **length_budget**: ≤ 40 chars
- **tone**: warning
- **must_keep**: MongoDB's verb for "drop" in this language, not a softer "remove"; the object "collection".
- **placeholders**: `%@` is the collection name.

## Database overview

#### `databaseOverview.collectionCount`

- **meaning**: The number of collections in the database, as the overview's title.
- **ui_placement**: Header title of the database overview table (`DatabaseOverviewModel.swift`, shown by `DatabaseOverviewView`).
- **length_budget**: ≤ 30 chars
- **tone**: neutral
- **placeholders**: `%lld` is the count. Wrapped in `^[…](inflect: true)` for automatic plural agreement; keep the wrapper where the language supports inflection.

#### `databaseOverview.sizesArentAvailableThis`

- **meaning**: Size numbers are missing because this database user lacks permission to read collection statistics.
- **ui_placement**: One-line notice under the overview header, after the server refused `$collStats` (`DatabaseOverviewView.swift`).
- **length_budget**: ≤ 90 chars
- **tone**: neutral
- **intent**: Explains the dashes in the table without alarming; nothing is broken in Bison.
