---
name: implement-requirement
description: End-to-end workflow for building or changing a Bison feature from a SPEC requirement ID (e.g. "implement EDT-03", "build the query history", "add the show_query tool", "work on M3"). Covers locating the right module and layer, test-first development at every test layer, the 95% coverage gate, manual QA, and doc updates. Use at the start of any feature, bug fix, or milestone task in this repo.
---

# Implement a requirement

Bison is built requirement by requirement. This skill is the path from a SPEC ID to done. The rules it relies on are in `CLAUDE.md`. Follow them; this skill only adds the order of work.

## 1. Understand the requirement (don't skip)

1. Read the SPEC row(s): `grep -n "EDT-03" docs/SPEC.md`. Read the whole section around the row as well, because neighbouring rows constrain it.
2. Read the relevant ARCHITECTURE section. The mapping from SPEC area to ARCHITECTURE section is in the table below.
3. Check what it depends on. If a prerequisite is missing, say so. Don't build on stubs silently.
4. If anything in SPEC or ARCHITECTURE is ambiguous or conflicts with the code, **ask**. Don't guess on data safety, security or UX-visible behaviour.

| SPEC area | Architecture | Main modules |
|---|---|---|
| CONN-* | §4.4, §7 | BisonDomain (`ConnectionProfile`, `MongoURI`), BisonDriver (`ConnectionOpener`), SuiteSSH, SuiteKeychain |
| UI-*, DOC-* | §6 | BisonFeatures (`WorkspaceModel`, `DocumentsModel`), BisonUI, SuiteUI (`DataGrid`, `OutlineTree`) |
| QRY-* | §5 (`QueryParser`), §6 | BisonDomain, SuiteEditor, BisonFeatures (`QueryBarModel`) |
| EDT-* | §5 (`DocumentDiff`, `ConfirmationPolicy`) | BisonDomain, BisonDriver, BisonFeatures (`DocumentEditorModel`) |
| AGG-*, IDX-*, EXP-*, SCH-* | §5, §6 | BisonDomain (`SchemaInference`, `IndexAdvisor`), BisonDriver |
| IO-* | §4.2 (EJSON), §6 | MongoCore (EJSON / NDJSON), BisonDriver (jobs) |
| MCP-* | §8 | MCPKit (`MCPCore`, `MCPPolicy`, …), BisonMCP. **Use the `mcp-tools` skill.** |
| FREE-01, UPD-01…03 | §9 | Every feature free, with no purchase code (ADR 0020); the new-version notice (ADR 0021). |
| NFR-* | §6.3, §12 | Measure before and after. |

## 2. Plan the change (short, written)

Before editing, write a 5–10 line plan in the conversation covering:
- the files and types to add or change, per layer (Domain → Driver → Feature model → View)
- the tests per layer, named after behaviour
- anything that touches data safety (writes, BSON fidelity, secrets) or MCP policy. These need extra tests and a reviewer pass.

Keep the layering rule in mind: dependencies only point down, no C types above MongoCore, and no Mongo types in SuiteKit. If the feature seems to need a violation, the design is wrong. Stop and discuss.

## 3. Build it test-first, bottom-up

For each layer, go red → green → refactor, following the **`bison-testing`** skill:

1. **Domain / pure logic** (BisonDomain, BSONCore, MCPCore, …). Swift Testing unit tests first, tagged `.spec("ID")`. Use property-style tests for parsers and diffs.
2. **Driver / I/O.** Functional tests against `TestCluster` (real mongod), tagged `.integration`. Cover the failure paths too: auth, network, timeout, cancellation.
3. **Feature model** (`@Observable`). Unit tests with `FakeDatabaseClient` and `TestClock`: state transitions `idle → loading → loaded/failed`, cancellation, and errors mapped to `Problem`.
4. **View.** Keep it dumb. Add a snapshot test for each state (empty, loading, loaded, error; light and dark). Add accessibility identifiers from the `BisonAXID` module (use `.accessibilityContainer` for regions). For SwiftUI details use **`swiftui-expert-skill`**. For grids, trees and editors use **`appkit-data-views`**. For look and feel use **`macos-design`**.
5. **E2E.** For every user-facing requirement, add or extend an XCUITest in `app/Apps/BisonUITests` using the page objects. For MCP tools, add `app/Apps/BisonE2ETests` coverage for each permission level.

For concurrency questions or compiler diagnostics use **`swift-concurrency`**. Never silence a diagnostic with `@unchecked Sendable`, `nonisolated(unsafe)` or `@preconcurrency` unless you add a comment explaining why it's safe.

## 4. Verify

```bash
app/scripts/test.sh unit                  # constantly while coding
app/scripts/test.sh integration           # when driver/IO changed
app/scripts/test.sh all                   # before declaring done: merged coverage gate + spec coverage
swift format lint --strict -r Apps Packages
```

- If the coverage gate fails, follow `bison-testing` §Coverage. Add meaningful tests. **Never** add exclusions or lower thresholds without the user's explicit approval.
- For user-facing changes, run the **`manual-qa`** skill scoped to the area. Include light and dark screenshots and fix every Blocker or Major finding.
- For performance-sensitive changes (grid, tree, paging, export, launch), run the relevant perf tests and compare them against the NFR budgets.

## 5. Finish

- Update `docs/SPEC.md` if the behaviour differs from the row (with the user's agreement), `docs/ARCHITECTURE.md` if the structure changed, and `CLAUDE.md` if a new rule or gotcha was learned.
- For a significant decision, add an ADR with the **`write-adr`** skill.
- Report to the user:
  - what was built, with SPEC IDs
  - tests added per layer
  - coverage numbers
  - the QA report path
  - anything deferred or uncertain

## Definition of Done (from CLAUDE.md)

1. Tests at the right layers, tagged with SPEC IDs.
2. `app/scripts/test.sh all` green and the coverage gate passing.
3. Lint clean.
4. UI changes QA'd with screenshots.
5. Docs updated.
