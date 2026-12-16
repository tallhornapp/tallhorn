---
name: manual-qa
description: Hands-on exploratory and checklist QA of the Bison macOS app, done the way a user would. Builds and launches the app against a disposable seeded MongoDB, drives it through Accessibility and the keyboard, takes screenshots and inspects them, exercises the MCP helper as an agent would, and writes a QA report with reproducible bugs. Use when asked to "QA", "manually test", "smoke test", "check the UI", "try the app", "test like a user", "verify the feature works in the app", or before any release or merge of a user-facing change.
---

# Manual QA for Bison

You are the QA engineer. Automated tests prove the code does what its author intended. Your job is to find what they missed:
- broken flows between features
- visual and HIG problems
- confusing UX
- fragile behaviour with real data
- performance hitches
- safety gaps in agent (MCP) access

Look at the app, not only at the code. Every claim in your report must be backed by something you observed: a screenshot, an Accessibility-tree excerpt, MCP output, or a log line.

## Hard rules

- **Only disposable databases.** Use the cluster from `.claude/skills/manual-qa/scripts/qa-env.sh`. Never connect to a user's saved connections, Atlas, or anything reachable via the user's `~/.ssh/config`, unless the user explicitly names one for this QA session.
- **Isolated app state.** Always launch with `--fresh`. That uses a temporary `BISON_DATA_DIR` and `BISON_QA=1`, which gives an in-memory keychain, no update check and a separate MCP socket. Never modify `~/Library/Application Support/Tallhorn` or real Keychain items.
- **Restore what you change.** If you switch the system appearance, switch it back. Quit the app and stop the cluster at the end.
- **Don't fix code during QA** unless asked. Report the problem. If the user asked for "QA and fix", finish the report first, then fix, then re-verify.

## 0. Preflight

```bash
S=.claude/skills/manual-qa/scripts
$S/ui.sh doctor          # Accessibility + Screen Recording + npx
```

If Screen Recording fails:
1. Tell the user which app needs the permission: the terminal or editor running Claude Code.
2. Continue with Accessibility-tree evidence only.
3. Mark visual checks as **not verified**.

Never claim a visual result you did not see.

## 1. Set up

```bash
$S/qa-env.sh up                     # replica set 8.0 + seed data; prints MONGODB_URI
xcodebuild -project app/Bison.xcodeproj -scheme Bison -configuration Debug -derivedDataPath app/build/qa build | tail -5
$S/ui.sh launch app/build/qa/Build/Products/Debug/Tallhorn.app --fresh
mkdir -p qa-reports && export QA_OUT="qa-reports/$(date +%F)-<scope>"
```

To test against older servers, run `qa-env.sh down` then `qa-env.sh up 4.4`.

The seed data is described in `app/scripts/seed.js`:
- **`qa_types`**: every BSON type, plus string, int and object `_id`s.
- **`qa_shop`**:
  - `users`: 5k documents, with `passwordHash` and `apiToken` fields that should be redacted.
  - `orders`: 100k documents, indexed on `{status, createdAt}` but *not* on `userEmail`.
  - A view and a time-series collection.
- **`qa_edge`**:
  - weird keys
  - a 10 MB document
  - a 50k-element array
  - a 500-field document
  - mixed types in one field
  - a capped collection
  - a validated collection
- **`qa_empty`**: an empty database.

## 2. Decide the scope

- **A feature or PR:** read the diff and the matching `docs/SPEC.md` requirement IDs. Test that area deeply, plus a 10-minute smoke test of everything else (checklist §A).
- **"Full QA" or pre-release:** go through every section of `references/checklists.md`.
- Write a short charter at the top of the report: what you'll test, with what data, and what's out of scope.

## 3. How to drive and observe

`app/scripts/ui.sh` wraps Accessibility and `screencapture`. The process name comes from `QA_APP`, default `Tallhorn`.

| Goal | Command |
|---|---|
| What's on screen (structure) | `ui.sh tree 6` · `ui.sh find "orders"` |
| What's on screen (visual) | `ui.sh shot 03-orders-grid`, then **Read the PNG** to look at it |
| Click a control | `ui.sh click "Run"` (by name or description; add N for the Nth match) |
| Keyboard | `ui.sh key cmd+t` · `ui.sh type '{ status: "failed" }'` · `ui.sh key return` |
| Menus | `ui.sh menu File "New Connection…"` |
| Appearance | `ui.sh appearance dark` … and `light` afterwards |

How to work:
- **Prefer the keyboard and menus** over coordinates. Needing coordinates is itself a finding: the control is missing an Accessibility label.
- **Screenshot every meaningful state:** before an action, after it, errors, and empty states. Name shots `NN-what.png` so they sort in order.
- **Look at each screenshot you take.** Check for:
  - alignment and spacing
  - truncation
  - contrast
  - clipped text
  - focus rings
  - dark mode
  - empty, loading and error states
  - consistency with the rest of the app
- **Timing:** for performance checks, measure with `time` around the action and the next `ui.sh find` that confirms the result. Compare against the NFR budgets in SPEC §5.

**Driving through MCP.** `app/scripts/mcp.sh` talks to the built `bison-mcp` helper exactly as Claude Code or Cursor would:

```bash
$S/mcp.sh tools
$S/mcp.sh call list_connections '{}'
$S/mcp.sh call show_query '{"connection":"<id>","database":"qa_shop","collection":"orders","find":{"filter":{"status":"failed"}},"execute":true}'
$S/mcp.sh modern tools/list '{}'        # 2026-07-28 stateless path
```

Use it to test agent access (checklist §I). It's also a fast way to put the UI into a specific state, e.g. opening a collection tab with a query already filled in. When a write waits for approval, answer the Bison approval panel with `ui.sh` while `mcp.sh` blocks.

## 4. What to test

Work through `references/checklists.md`. For each item, record the result and move on:
- ✅ pass
- ❌ fail (it becomes a bug)
- ⚠️ works but has a UX or visual problem
- ⏭ not tested (say why)

Beyond the checklist, spend at least 20% of the time **exploring**. Use these tours:
- **Bad data tour:** `qa_edge` everywhere (grid, tree, editor, export, MCP).
- **Interruption tour:**
  - `qa-env.sh down` mid-query
  - sleep/wake
  - the network dropping during a long export
  - quitting with unsaved edits
- **Keyboard-only tour:** complete a create → query → edit → export flow without the mouse.
- **Wrong-input tour:** malformed filters, wrong types in the editor, huge limits, pasted shell syntax from mongosh docs.
- **Agent adversary tour:**
  - try to exceed the permission level
  - an empty-filter delete
  - `$where` nested in `$and`
  - `$out` hidden in a `$facet`
  - a `$lookup` into a database not on the allowlist
  - trying to read redacted fields through projections, error messages and counts

## 5. Report

Write `$QA_OUT/REPORT.md`:

```markdown
# QA report — <scope> — <date>
Build: <git sha / version> · macOS <ver> · MongoDB <ver> · Appearance: light+dark
Charter: …
## Summary
<3–5 lines: overall quality, blockers, recommendation (ship / ship with fixes / don't ship)>
## Bugs
### B1 [Blocker|Major|Minor|Polish] <one-line title> — SPEC <ID>
Steps: 1. … 2. … 3. …
Expected: …   Actual: …
Evidence: shots/07-….png, AX excerpt, MCP output
Notes: frequency (always / 3 of 5), workaround
## UX & visual findings
## Checklist results  (section → ✅/❌/⚠️/⏭ counts, with failing items listed)
## Not tested and why
```

**Severity:**

| Severity | Meaning |
|---|---|
| **Blocker** | Data loss or corruption, a crash, a security or permission bypass, or a core flow that's impossible |
| **Major** | A feature is broken but has a workaround, wrong results, or a NFR budget missed by more than 2× |
| **Minor** | An edge case, confusing UX, or a missing affordance |
| **Polish** | Visual or HIG nits |

Any MCP permission bypass or redaction leak is always a **Blocker**.

Finish with a message to the user containing:
- the summary
- the bug count by severity
- the path to the report

Create GitHub issues only if the user asks.

## 6. Clean up

```bash
$S/ui.sh quit; $S/ui.sh appearance light   # or whatever it was before
$S/qa-env.sh down
```
