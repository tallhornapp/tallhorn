# Tallhorn (the code says Bison)

**The product is called Tallhorn** (renamed from Bison, ADR 0019): every name a person or agent reads says Tallhorn, the website is tallhorn.app, the icon is an ibex. Everything it registers or saves on a Mac says Tallhorn too, since 1.4.0 (ADR 0023): the bundle ID `app.tallhorn`, `app.tallhorn.*` Keychain services and log subsystems, `Application Support/Tallhorn`, `tallhorn.dashboard`. Those are permanent: changing one needs a migration. Only code names (modules, types, targets, the scheme, `BISON_*` hooks) keep "Bison" on purpose; `test_app_names.py` checks. Write new user-facing text as "Tallhorn"; "Bison" below means the codebase.

A native macOS MongoDB client (Swift 6, SwiftUI + AppKit, macOS 15+). It includes a built-in MCP server so AI agents can query databases and drive the app under per-connection permissions. Code that knows nothing about MongoDB lives in **SuiteKit** and must stay app-agnostic.

Read before working:

| Doc | What it's for |
|---|---|
| [docs/SPEC.md](docs/SPEC.md) | What the app does. Requirement IDs like `EDT-03` and `MCP-22`. |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | How it's built: modules, concurrency, driver, MCP, security. |
| [docs/adr/](docs/adr/) | Decisions, with the alternatives that were turned down. |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Building, testing and sending a change. |

When a task references a requirement ID, read that row in SPEC.md first. If the code and the docs disagree, ask. Don't silently change either one.

## Stack (pinned — update here when bumping)

| Area | Choice |
|---|---|
| Toolchain | Xcode 26.4+ (Swift 6.3 compiler; Swift 6.2 language features), Swift 6 language mode, strict concurrency complete. The developer's Mac has Xcode 27.2 (Swift 6.4) on macOS 27.2 since 2026-12-15 |
| Deployment | macOS 15.0, universal (arm64 + x86_64) |
| Project | XcodeGen (`app/project.yml`). The generated `.xcodeproj` is gitignored, except `project.xcworkspace/xcshareddata/swiftpm/Package.resolved`, which pins the app's package versions (builds pass `-onlyUsePackageVersionsFromResolvedFile`). Code lives in local SwiftPM packages under `app/Packages/`. |
| MongoDB driver | libmongoc/libbson **2.5.x**, plus OpenSSL 3 and zstd, as the static `CMongo.xcframework` (built by `app/scripts/build-cmongo.sh`, never vendored as source) |
| Persistence | GRDB 7 (SQLite, WAL) for connections, history and the audit log; plain JSON files for user-facing documents (saved queries local, dashboards shareable). Keychain (data-protection keychain) for every secret. `UserDefaults` only for UI prefs. |
| UI | SwiftUI for the shell, forms, settings and sheets. AppKit (`NSTableView`, `NSOutlineView`, TextKit) for the grid, tree and code editor. |
| Editor | `SuiteEditor`, built on NSTextView: `CodeField` (syntax colouring from a tokenizer the caller supplies, restyled incrementally; error underline; autocomplete) and `PlainTextEditor` (plain text with every substitution off). No third-party editor. |
| Distribution | **Free, every feature included, with no purchase code (ADR 0020).** A sandboxed app, signed and notarized, on GitHub Releases. Pushing a version tag builds it (`.github/workflows/release.yml`). The downloaded app says when a newer version exists and never installs anything (ADR 0021) |
| SSH | Built-in libssh2 **1.11.1** (`CSSH2.xcframework`, `scripts/build-cssh2.sh`) in `SuiteSSH`. No ssh-agent or ProxyCommand in the sandbox |
| C libraries | Three static XCFrameworks in `app/Vendor/`: `COpenSSL` (OpenSSL 3.5.8, the only copy, exposed by SuiteKit), `CMongo` (libmongoc/libbson 2.5.5 + zstd) and `CSSH2`. Both link against COpenSSL; the build scripts fail if either embeds OpenSSL symbols |
| Strings | `app/Localizations/<lang>.json` (+ SuiteKit's `Packages/SuiteKit/Localizations/`) is the source; `Tools/BuildStrings` generates the one app catalog `Generated/Localizable.xcstrings`, and `Generated/InfoPlist.xcstrings` from the `infoPlist.<PlistKey>` keys (keep their English equal to `project.yml`'s Info.plist values). Code uses dotted keys with an English `defaultValue` |
| Tests | Swift Testing (unit/functional), XCTest (XCUITest E2E; performance tests are planned for M8), swift-snapshot-testing |

Do **not** add a dependency without asking. Specifically: no TCA, no SwiftData, no MongoKitten, no Alamofire and no Combine-heavy code.

**SDK vs. OS versions**
- We build with the **macOS 26 SDK or newer** (27.2 on the developer's Mac) and deploy to **macOS 15**. Users also run **macOS 27**.
- APIs marked macOS 27, SDK 27 or Xcode 27 (for example `NSView.cornerConfiguration`, `ToolbarOverflowMenu`, `visibilityPriority`, `Document`/`DocumentReader`, `ArrangementView`) **do not exist in the macOS 26 SDK**, which the code must still build with. Never use them, even if a skill or doc suggests them. (`if #available(macOS 27, *)` around older APIs is fine.)
- Gate macOS 26 APIs with `if #available(macOS 26, *)`, never with `iOS 26`. Fallbacks live in `SuiteDesign`.

**Concurrency settings**
- UI targets use `.defaultIsolation(MainActor.self)`. All other targets are nonisolated.
- `NonisolatedNonsendingByDefault` is on everywhere.
- Heavy pure work goes in `@concurrent` functions that return `Sendable` values. Don't use `Task.detached`.
- Blocking C work runs on `MongoWorker` thread executors.

## Repository layout

```
app/                        all app source (the Xcode project is generated here)
  project.yml               XcodeGen spec → app/Bison.xcodeproj (gitignored, except its Package.resolved pins)
  .swift-format             formatter config
  Apps/Bison/               thin app target: @main (BisonApp.swift), the sandbox entitlements (Release only), Info.plist; scenes live in BisonUI
  Apps/BisonMCPHelper/      `bison-mcp` stdio helper executable (≈ main.swift → MCPStdioRelay)
  Apps/BisonUITests/        XCUITest end-to-end suites
  Packages/SuiteKit/        app-agnostic: SuiteCore, SuiteDesign, SuiteUI (grid/tree/panels), SuiteEditor,
                            SuiteStorage, SuiteKeychain, SuiteSSH,
                            SuiteDiagnostics, SuiteSettings (empty placeholders), MCPKit (MCPWire, MCPCore, MCPPolicy, MCPAudit,
                            MCPTransports, MCPAppKitUI, MCPStdioRelay), SuiteTestSupport
  Packages/MongoKit/        CMongo (binary), BSONCore (pure Swift BSON), MongoCore (libmongoc wrapper),
                            MongoTestSupport (mongod runner, fixtures)
  Packages/BisonKit/        BisonDomain, BisonDriver, BisonMCP, BisonFeatures, BisonUI, BisonTestSupport
  Vendor/                   CMongo, COpenSSL and CSSH2 xcframeworks, built locally by scripts/build-*.sh from checksum-pinned sources (never committed)
  scripts/                  bootstrap, build-cmongo, test, coverage-check, release
  Localizations/            en.json (source of every app string) and one <lang>.json per language
  Generated/                Localizable.xcstrings, generated by Tools/BuildStrings (never edit by hand)
  Tools/BuildStrings/       `build-strings` (generate the catalog) and `build-strings check`
  spikes/                   throwaway Phase-0 spike code
  build/                    local build output (gitignored)
docs/                       SPEC, ARCHITECTURE, adr/, qa/ (the manual checklist), release/ (notes per version), spikes/
.claude/                    skills, hooks and settings for coding agents
```

Paths in this file and in the skills are relative to the **repo root** unless a command says `cd app` first.

## Commands

The root `Makefile` wraps these (`make` lists the targets): `make test`, `make build`, `make run`, `make lint`, `make bump [part=patch|minor|major]`. `make dmg` needs the maintainer's Apple account.

```bash
app/scripts/bootstrap.sh                 # installs tools if missing, builds CMongo.xcframework if absent, generates app/Bison.xcodeproj
git config core.hooksPath .githooks      # bootstrap does this: .githooks/pre-commit runs gitleaks on staged text and refuses key files and unknown binaries (exceptions: .githooks/allowed-files)
xcodegen generate --spec app/project.yml # after adding/removing targets, packages or test targets
app/scripts/test.sh unit                 # all package tests (unit + snapshot), no MongoDB — the inner loop
app/scripts/test.sh integration          # package tests + integration tests against a real mongod (pinned mongodb-runner)
app/scripts/test.sh ui                   # XCUITest E2E — takes over mouse/keyboard for ~1 min; warn the user first
app/scripts/test.sh all                  # integration + ui + merged coverage gate + spec coverage + strings check + script tests (the full gate before a merge; GitHub runs the checks that need no screen and no MongoDB)
app/scripts/test.sh coverage             # re-run the coverage gate on existing app/build/*.xcresult
app/scripts/test.sh snapshots            # re-record every snapshot reference, then run the unit tests against them (an idle Mac; see Snapshot tests)
app/scripts/test.sh swiftpm              # package tests + coverage gate via `swift test` only (no Xcode test runner). Use when xcodebuild testing is stuck, e.g. waiting for Automation Mode authentication; UI-only code then shows as uncovered
app/scripts/spec-coverage.sh             # which SPEC IDs have tests; fails if an MVP requirement (Tag M in SPEC.md) has none
app/scripts/mongodb-runner.sh ls         # the pinned mongodb-runner (npm ci of scripts/mongodb-runner/package-lock.json); never npx it
python3 -m unittest discover -s app/scripts -p "test_*.py"   # tests of the scripts themselves (coverage gate, test.sh, build-cmongo, …)
app/scripts/release.sh dmg               # the download; sends the build to Apple's notary service (needs go-ahead)
app/scripts/acknowledgements.py          # regenerate the Acknowledgements after bumping a vendored library or package
make strings                             # regenerate app/Generated/Localizable.xcstrings from the JSON
make strings-check                       # catalog current, code defaultValues == en.json, no bare literals in Text("…")/Button("…")/.help("…")…, placeholders intact (test.sh runs it)
make strings-types                       # full build with string extraction; checks every placeholder type against en.json
xcrun swift-format lint --strict --recursive --configuration app/.swift-format app/Apps app/Packages
xcodebuild -project app/Bison.xcodeproj -scheme Bison -onlyUsePackageVersionsFromResolvedFile -derivedDataPath app/build/dd build
open -n --env BISON_UI_TEST=1 --env BISON_SAMPLE_CATALOG=1 app/build/dd/Build/Products/Debug/Tallhorn.app   # demo mode
```

Builds use only the package versions in the tracked `app/Bison.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` (the rest of the generated project stays ignored). After changing a package dependency, update it on purpose (Xcode ▸ File ▸ Packages, or `xcodebuild -resolvePackageDependencies`) and keep the packages' own `Package.resolved` files on the same versions (`scripts/test_package_pins.py` checks).

Run a single test while iterating:
- `swift test --package-path app/Packages/BisonKit --filter WorkspaceModelTests`
- `SUITE_INTEGRATION=1 swift test --package-path app/Packages/BisonKit --filter LiveCursorSessionIntegrationTests` (integration tests need `SUITE_INTEGRATION=1`)
- `xcodebuild test -project app/Bison.xcodeproj -scheme Bison -onlyUsePackageVersionsFromResolvedFile -derivedDataPath app/build/dd -only-testing:BisonUITests/MainWindowUITests/testOpeningAConnectionRevealsDatabasesAndCollections`

Debug-only launch hooks: `BISON_DATA_DIR`, `BISON_QA=1`, `BISON_UI_TEST=1`, `BISON_TEST_MONGODB_URI` (seeds a "Test Cluster" connection), `BISON_SAMPLE_CATALOG=1` (in-memory demo catalog with a working "Sample" and a failing "Unreachable" connection), `BISON_LATEST_VERSION` (a stand-in for the newest version: `9.9.9`, `9.9.9@99.0`, `current`, `error` or `slow`; without it there is no update check). Release builds ignore them all.

## Architecture rules (enforced in review)

1. **Layering: dependencies point down only.**
   `BisonUI → BisonFeatures → BisonDomain / BisonMCP → BisonDriver → MongoCore → CMongo`, with SuiteKit available to all.
   - SuiteKit must never import MongoKit or BisonKit.
   - BisonDomain has no UI imports, and BSONCore has no C imports.
2. **C stays in MongoCore.** No `OpaquePointer`, `bson_t` or `mongoc_*` above MongoCore. Every public MongoCore type is `Sendable` and value-based. Documents cross layers as `BSONDocument` (raw bytes + lazy decoding).
3. **Blocking I/O never touches the main thread or the cooperative pool.**
   - libmongoc calls run only on a `MongoWorker` actor pinned to a dedicated thread (`ThreadExecutor`).
   - A worker's client, cursors and sessions never leave its thread.
   - Pool workers ≤ `maxPoolSize`.
4. **UI modules use default MainActor isolation** (`-default-isolation MainActor`). Domain and driver modules are nonisolated. Mark heavy pure functions such as BSON decoding, flattening and schema inference as `@concurrent`.
5. **State:**
   - One `@Observable @MainActor` model per feature.
   - Views are dumb. Anything with a branch worth testing goes in the model or the domain layer.
   - Inject dependencies through initializers using protocol-typed clients (`DatabaseClient`, `KeychainClient`, `Clock`, …). No singletons except `AppEnvironment` at the composition root.
6. **Every long operation is cancellable.** It carries `maxTimeMS` and a `comment: "tallhorn:<uuid>"`, honors `Task` cancellation, and reports progress. See ARCHITECTURE §4.5 for the cancellation layers. libmongoc has no CSOT.
7. **MCP policy lives in the app**, in `MCPPolicy` and `BisonMCP`. The app ships only the localhost HTTP transport (ADR 0016); the stdio helper is deferred and, if it returns, stays a dumb relay. Tools never bypass `PolicyEngine`, and every request produces exactly one audit record.
8. **SuiteKit APIs are generic.** No Mongo or Bison names. If a second app couldn't use it, it doesn't belong in SuiteKit.

## Data safety (non-negotiable)

- **Keep BSON types exact.**
  - Never route values through `Double`, `JSONSerialization` or `Codable` defaults.
  - Int64 and Decimal128 stay exact.
  - Dates keep milliseconds.
  - Key order is preserved.
  - Use `BSONCore` for everything, plus libbson's EJSON for import and export.
- Edits write `$set`/`$unset` of the changed paths only, with a conflict guard. Never replace a whole document unless the user chose "Replace".
- Writes, deletes, drops, `$out`/`$merge` and bulk operations go through `ConfirmationPolicy`. Production connections always confirm.
- **Secrets:**
  - Only in the Keychain.
  - Never in GRDB, UserDefaults, logs, crash reports, exports, the audit log or MCP output.
  - Log with `Logger` and `privacy: .private` for anything user-derived.
- Treat document contents as **untrusted input** everywhere: rendering, MCP output and exports.

## Design system: modern, beautiful, native

Bison should feel like an Apple app made by people who care about details. When unsure, do what Xcode, Finder, Mail or Instruments do.

**Load the `macos-design` skill for any UI work.** It holds the full HIG digest (macOS 15, 26 and 27), the Bison window anatomy and the review checklist. The summary:

**Structure**
- `NavigationSplitView`: a sidebar (source-list material) and a content area, plus an optional `.inspector` on the right for document details. There are no in-app tabs: the sidebar goes connection ▸ database ▸ collection ▸ section (Documents / Aggregation / Indexes), with Recents at the top, and each collection keeps its state. The window title is the collection name. Window tabs stay native.
- A unified toolbar with **≤ 3 groups**:
  - symbols without borders
  - at most one prominent (tinted) item, on the trailing side
  - a tooltip on every item
  Put the rest in menus or ⌘K.
- Standard window chrome. No custom title bars, and no web-style headers or hamburger menus.
- Every command lives in the menu bar with a shortcut (standard ones first: ⌘N, ⌘T, ⌘W, ⌘R to run, ⌘. to cancel, ⌘F, ⌘K). Context menus mirror the menu-bar commands.
- **Menu bar items are text-only, with no icons.** Context menus may use standard symbols, but only when every item in the group has one.
- Settings use the `Settings` scene with toolbar-style panes, not a sheet. There is never a Settings button in the toolbar, and no in-app light/dark toggle.
- Use alerts only for irreversible or blocking cases, with a specific verb ("Drop Collection") and Cancel. Never show an alert for undoable actions or at launch.

**Liquid Glass (macOS 26) and back-compat**
- Build with the macOS 26 SDK so system controls, toolbars and sidebars pick up Liquid Glass automatically.
- Use `glassEffect`, `GlassEffectContainer` and `.buttonStyle(.glass)` only through the `SuiteDesign` wrappers, which fall back to materials (`.bar`, `.regularMaterial`) on macOS 15 via `if #available(macOS 26, *)`.
- Glass belongs to floating controls and chrome, never to content such as the grid, editor or tree.

**Tokens** (`SuiteDesign` only; no magic numbers or hex values in feature code)
- **Spacing:** 4-pt grid (`Spacing.xxs 2, xs 4, s 8, m 12, l 16, xl 24, xxl 32`). Standard control sizes. Form labels right-aligned in two-column `Form` grids.
- **Typography:** SF Pro through semantic styles (`.body`, `.callout`, `.headline`, `.caption`). **SF Mono** for data, code and identifiers, with a user-adjustable "data font size" token.
- **Color:**
  - Semantic system colors only (`.primary`, `.secondary`, `Color(nsColor: .controlBackgroundColor)`), plus the app's `ValueTypePalette` (distinct, colorblind-safe, light and dark variants, ≥ 4.5:1 contrast).
  - The palette is identical in the grid, tree, editor highlighting and JSON view.
  - Environment colors (production red, staging orange, custom) appear only as a thin window bar and a sidebar badge. Never flood surfaces.
- **Icons:** SF Symbols only, with consistent rendering (hierarchical) and weight matching the adjacent text. One symbol per concept, defined in `Symbols.swift`.

**States: every screen designs all of them**
- **Empty:** `ContentUnavailableView` with an action. For example, "No connections yet" with "New Connection" and "Paste URI".
- **Loading:** a skeleton or placeholder with a stable layout. A spinner only after 300 ms. No layout jumps when data arrives.
- **Error:** inline, human-readable, and actionable ("Can't reach cluster0.mongodb.net — check your IP access list"). The raw error sits under a disclosure. Never an alert for recoverable errors, and never a raw C or driver error string alone.
- **Partial:** "10,000+" counts, "truncated" chips, "Show more" rows.

**Motion and feedback**
- Short system animations (`.smooth`, ≤ 0.25 s) for insert, remove and expand.
- Respect `accessibilityReduceMotion`.
- No bouncing or decorative animation on data views.
- Show progress for anything over 300 ms. Show elapsed time plus a Cancel button for anything over 2 s.

**Craft checklist** before calling UI done:
- Light, dark, Increase Contrast and Reduce Transparency all look intentional.
- The minimum window size (940×600: a 220 pt sidebar and a 720 pt detail column, `MainWindowLayout`) has no clipping, and neither has the default 1200×760. Text that doesn't fit truncates with a tooltip; nothing runs off a window's or sheet's edge, and no sheet is larger than its window.
- Long names, unicode and RTL strings are truncated with tooltips.
- Keyboard-only use works, and focus rings are visible.
- VoiceOver labels are present on every control and on grid headers.
- Tooltips on icon-only buttons.
- Destructive buttons are red and never the default.
- Screenshots are included in the PR for UI changes (see manual QA).

## Testing policy

**Targets (enforced by `app/scripts/test.sh all` through `app/scripts/coverage-check.py` + `app/scripts/coverage.json`):**
- **≥ 95% line coverage per target and overall**, measured on the merged unit + functional (+ UI) results.
- **≥ 80% for every individual file.**
- Exclusions are only for generated code, previews, `@main` entry points and the prebuilt C library. Each one needs a written reason in `coverage.json`, and adding one needs the maintainer's approval.
- Never lower the thresholds. Never write tests that only execute lines without asserting behaviour.

| Layer | Framework | Scope | Where |
|---|---|---|---|
| **Unit** | Swift Testing | Pure logic, with fakes for I/O: BSON codec, query and shell parser, EJSON, schema inference, ESR index advisor, redaction, MCP wire/protocol/policy, view models with fake clients, AppKit views (instantiate, feed, assert cells) | `app/Packages/*/Tests/*Tests` |
| **Functional** (integration) | Swift Testing, `.tags(.integration)` | Real `mongod` (8.0 by default, other versions through `BISON_TEST_MONGODB_VERSION`; standalone and replset) through the real driver. Paging, cancellation, explain, CRUD fidelity round-trips, import/export, MCP pipeline in-process over a real socket, GRDB migrations, Keychain (test access group) | `app/Packages/*/Tests/*IntegrationTests` |
| **Snapshot** | swift-snapshot-testing | SuiteUI and Bison components and screens: light/dark, empty/loading/error states | `…/Tests/*SnapshotTests` |
| **E2E: UI** | XCUITest | Real app, seeded mongod, user flows from SPEC. **Every user-facing SPEC requirement gets at least one E2E test.** | `app/Apps/BisonUITests` |
| **E2E: MCP** | — | Deferred with the stdio helper (ADR 0016). The localhost HTTP transport is tested in-process over a real socket (`MCPTransportsTests`, `BisonMCPTests`) and by the `manual-qa` skill's `mcp.sh`. | — |
| **Performance** | XCTest `measure` + signposts | The NFR budgets in SPEC §5 (first page, scroll, 10 MB document, launch). Planned for M8; not written yet. | `app/Apps/BisonUITests/Performance` |

**Rules**
- **TDD for domain logic.** Write the failing test from the SPEC requirement first, then the code. Name tests after behaviour: `@Test("update writes only changed paths")`.
- Tag each test with its SPEC ID where one applies: `.spec("EDT-03")`. `app/scripts/spec-coverage.sh` reports requirements that have no tests and fails for an MVP (Tag M) requirement without one.
- **Fakes over mocks.** Every client protocol has an in-memory fake in `*TestSupport`. No sleeps: use an injected `Clock` (`TestClock`) and `AsyncStream`-driven expectations. Tests must pass with `--parallel` and in random order.
- **Integration tests** use `MongoTestSupport.TestCluster`, which is shared per run and started through the pinned `app/scripts/mongodb-runner.sh`. They run only with `SUITE_INTEGRATION=1` (`test.sh integration|all` sets it). Each test gets a unique database name (`test_<uuid>`) and drops it on teardown.
- **E2E launch contract.** The app honours:
  - `BISON_DATA_DIR`: isolated GRDB and settings.
  - `BISON_QA=1` / `BISON_UI_TEST=1`:
    - isolated state (a scratch data directory when `BISON_DATA_DIR` isn't set; never the person's real data)
    - in-memory keychain
    - animations off (`BISON_UI_TEST=1` only)
  - `BISON_TEST_MONGODB_URI`: seed connection.
  - `BISON_SAMPLE_CATALOG=1`: the in-memory demo catalog.
  - `BISON_LATEST_VERSION`: what the check for a new version finds. No test asks the real address.
  - `BISON_QA_AGENTS_TOKEN` / `BISON_QA_AGENTS_PORT` / `BISON_QA_AGENT_CONFIRMATION`: agent access on from launch.
  These hooks are honoured only in Debug builds (`LaunchConfiguration.honourTestHooks`); Release compiles the code but never reads them.
- Accessibility identifiers (`.accessibilityIdentifier("documents.grid")`) go on every control that E2E tests touch. They are defined as constants in the `BisonAXID` module (no UI code) and shared with the UI tests.
- **Swift Testing gotchas:**
  - Don't put `@Suite` on types only to set a display name; use it only when a trait is needed. Thousands of named suites make emit-module slow.
  - XCUITest and `measure` stay on XCTest.
- **Snapshot tests:** references are recorded on the maintainer's Mac, not on GitHub, whose macOS draws some symbols differently: `app/scripts/test.sh snapshots` re-records them (`TEST_RUNNER_SNAPSHOT_RECORD=1`, then verifies). Run it on an idle Mac, look at every changed PNG, commit. After a macOS update, re-record once so the references match the Mac that runs the tests. Use `perceptualPrecision: 0.98`.

**Definition of Done** for any change:
1. Tests added or updated at the right layers.
2. `app/scripts/test.sh all` is green with the coverage gate passing.
3. `swift format lint` is clean.
4. For UI changes, the `manual-qa` skill has been run on the affected area and its report is linked, with screenshots in light and dark.
5. SPEC, ARCHITECTURE and CLAUDE.md are updated if behaviour or architecture changed.

## Manual QA

Use the **`manual-qa` skill** (`.claude/skills/manual-qa/`) after any user-facing change and before every release. It:
- starts a disposable seeded MongoDB (`qa-env.sh`);
- launches the Debug app with an isolated data directory;
- drives it through Accessibility (`ui.sh`) and through MCP as an agent would (`mcp.sh`);
- inspects screenshots;
- writes `qa-reports/<date>-<scope>/REPORT.md`.

Never point QA at the user's real connections.

The release checklist of manual checks per area, and which areas have been reviewed, is [docs/qa/MANUAL-QA-CHECKLIST.md](docs/qa/MANUAL-QA-CHECKLIST.md). Add checks there when a feature ships, and mark an area reviewed only after the user has tried it.

## Skills, subagents and tools

The project skills live in `.claude/skills/`. Load the matching skill **before** starting the work.

| Situation | Skill |
|---|---|
| Starting any feature, fix or milestone task (SPEC ID) | `implement-requirement` |
| Writing or fixing tests, coverage gate failing, flaky tests | `bison-testing` (+ `swift-testing-expert` for API details) |
| Any view, window, menu, toolbar, icon or copy; design review | `macos-design` |
| SwiftUI code | `swiftui-expert-skill` (vendored; read its Bison overrides) |
| Grid, tree, code editor, any NSTableView/NSOutlineView/NSTextView or SwiftUI↔AppKit bridge | `appkit-data-views` |
| Concurrency, actors, Sendable, compiler diagnostics | `swift-concurrency` (vendored; read its Bison overrides) |
| MongoKit / BisonDriver / libmongoc / BSON / EJSON / cancellation | `mongo-driver` |
| MCP server, tools, policy, helper, transports | `mcp-tools` |
| Adding user-facing strings; translating a language | `localize` |
| Reviewing or auditing a language's translations | `review-localization` |
| Accessibility audit | `appkit-accessibility-auditor` / `swiftui-accessibility-auditor` (vendored) |
| App icon (`.icon`, Icon Composer 1.x) | `compose-app-icon` (vendored) |
| Hands-on QA of the running app | `manual-qa` |
| Recording a decision | `write-adr` |

**Tools**
- The `swift-lsp` plugin provides SourceKit-LSP code intelligence.
- `.mcp.json` registers Xcode's own MCP server, `xcode` (`xcrun mcpbridge`). It needs Xcode running with Settings ▸ Intelligence ▸ Model Context Protocol ▸ Xcode Tools enabled. Its tools: BuildProject, RunSomeTests, DocumentationSearch, RenderPreview, and more.
- A PostToolUse hook runs `swift-format` on edited `.swift` files once `app/.swift-format` exists.
- Third-party skill provenance and modifications: `.claude/skills/THIRD_PARTY.md`. Never update vendored skills without reviewing the upstream diff.

## Swift style

- `swift format` with the repo's `app/.swift-format`: 4-space indent, 120 columns.
- Prefer value types, `let`, and explicit access control (`package` for cross-module-internal APIs).
- Use typed throws where the error set is closed (`throws(MongoError)`).
- Model domain errors as enums with a user-facing message and a recovery suggestion.
- No force-unwraps or `try!` outside tests.
- Every `@unchecked Sendable` has a comment explaining why it's safe.
- Comments explain *why*, not *what*. Public SuiteKit APIs get doc comments.
- Localize every user-facing string with a dotted key and an English default: `String(localized: "area.name", defaultValue: "English \(value)")`, and add the English to `app/Localizations/en.json` (SuiteKit: `suite.area.name` in `Packages/SuiteKit/Localizations/en.json`). No English keys, no bare literals in `Text("…")`/`Button("…")`, no `bundle:` (one catalog in the app's main bundle serves every package). Then `make strings`. `make strings-check` fails on any drift. MCP text for agents, raw error `details` and logs stay English. Details: the `localize` skill.
- Log with `Logger(subsystem: "app.tallhorn.<module>", category:)`. Never use `print`.

## Known gotchas (from research — see ARCHITECTURE for details)

**SwiftUI**
- `Table`/`List` jank with large or dynamic-column data on macOS 15.5+. Use `SuiteUI.DataGrid` (NSTableView).
- `ForEach($observable.array)` crashes when the array shrinks. Iterate IDs instead.
- `.commands` can't override ⌘W. Route Close through the window's `performClose:`.
- Use `(s as NSString).length` rather than `String.count` for very large strings in AppKit text paths.
- Never use SwiftUI `TextEditor` (or a vertical `TextField`) for code, JSON or multi-line lists: smart quotes and dashes stay on, and a vertical `TextField` submits the sheet on Return. Use `SuiteEditor.PlainTextEditor` or `CodeField`.
- Present a confirmation from inside the sheet that asked for it. A sibling `.sheet` only appears after the first sheet closes (then confirming writes what the user cancelled).
- SwiftUI cancels `NSApplication.terminate(_:)` by itself, without asking the app delegate, while one of its sheets is still presented in the model. Close sheets through their models (`AppQuit.discardEditors`), then terminate a run-loop turn later; ending the sheet windows isn't enough.
- App commands (⌘Q included) don't reach a sheet in which nothing has focus: give every sheet an initial focus (`.defaultFocus`), as its first field should have anyway.
- A sheet sized by a `Form` resizes its window during its first layout (AppKit logs layout recursion): give the scrolling area a fixed height.
- Reloading an `NSTableView` that has no columns (a hidden pinned table) gives it a negative width ("Invalid view geometry"): reload only tables with columns.
- `"\r\n"` is one Swift `Character`: split text into lines with `isNewline`, never on `"\n"`.
- Text views register Undo on **their own** undo manager (`undoManager(for:)`), never the window's: SwiftUI frees them while the window lives on, and ⌘Z then crashed in actions left behind.
- A plain macOS button ignores `role: .destructive` and `.tint` for its color: use `SuiteDesign.destructiveLabel(_:)`.
- A segmented `Picker` makes every segment as wide as the widest label. macOS 26.5 squeezes it into a narrower space, but another 26 release didn't, and its natural width then widened the whole container: the New Connection sheet's six tabs (654 pt in 560) ran its content off both edges. In a fixed-width container use `SuiteUI.FittedSegmentedPicker` (segments sized to their labels, a pop-up menu when even those don't fit). A layout is only safe if no AppKit control is squeezed below its `intrinsicContentSize` (`WindowFitTests.controlsThatDontFit`).
- VoiceOver gets no `accessibilityValue` from a `.combine`d element or a Swift Charts mark: put the value in the label. A `Stepper`'s own value is its step count, so give it `.accessibilityValue`. In a grouped `Form`, a `Toggle`'s or `Picker`'s label is a separate title element, and accessibility press doesn't drive them in tests: assert their values instead.
- `String(localized:)` doesn't apply `^[…](inflect: true)`: read it through `AttributedString(localized:)` and take its characters. Foundation only inflects words it knows ("doc" stays "2 doc").
- A `.task` on a view that its own load replaces (a "Loading…" row that `.loading` swaps for another) is cancelled at once, and the live driver then sends nothing and throws `CancellationError`. Run loads that several views share in a model-owned task (`WorkspaceModel.loadCollections`), and never show a `CancellationError` as a failure.
- A sidebar disclosure chevron follows its row's first text baseline, and an `HStack` reports its topmost child's: small accessories (a status dot, a lock, a badge, a mini spinner) lift the chevron. Mark them `excludedFromFirstTextBaseline()` (SuiteDesign; never inside a `.firstTextBaseline`-aligned stack or grid).
- An `NSViewRepresentable`'s `sizeThatFits` sets its view's frame, but Auto Layout still holds pinned subviews to the view's `intrinsicContentSize`: when the frame is shorter, they stay taller and, the view being unflipped, stick out of its **top** (a filling `CodeField` hid a long script's first lines while its own frame looked right). Return `noIntrinsicMetric` for a size the view doesn't decide, and in tests check the inner view's frame, not only the representable's.
- `NSTextView` scrolls its selection into view when it's resized, so setting a text before the view has its width leaves it scrolled past its top inset. A parent's `layout()` runs too early to undo that: the clip view is sized later, in the scroll view's own layout (`CodeFieldTextView.setFrameSize`).
- macOS 27 draws selectable text (`.textSelection(.enabled)`) in a view of its own: it drops an `accessibilityLabel` (use `SuiteDesign.readAsText(_:)`), and a right-click on it opens the system's text menu instead of the context menu around it (`selectableUnderItsMenu()`).
- Name an icon-only `Menu` with a `Label` in `.labelStyle(.iconOnly)`, not `accessibilityLabel`: on macOS 27 VoiceOver also gets the symbol's own name ("More").
- A vertical `fixedSize` on text in the main window's detail column makes the split view as tall as the text at its narrowest (1,561 pt once) and pushes the window's content out of view. Let the text wrap by itself; only a sheet, a scroll view or a fixed width can take it.
- `@AppStorage` and `UserDefaults(suiteName:)` must share **one** instance per suite: a new instance per access left Settings and the window watching different objects.

**libmongoc**
- Call `mongoc_init()` once, and set up logging early.
- Set error API **v2** on the pool.
- Build with `ENABLE_SHM_COUNTERS=OFF`.
- OpenSSL needs an explicit `ca_file`: export system and user anchors to PEM at launch (`TLSTrustStore`).
- No `timeoutMS` (CSOT) and no cross-thread interrupt.
- A socket timeout of 0 means "don't wait at all"; -1 is unlimited (operations without a time limit, such as index builds).
- A write's `CancellationError` means nothing was sent: a write stopped after it was sent throws a `Problem` saying it may have been applied (ARCHITECTURE §4.5).
- Cursor and `bson_t` pointers are valid only until the next call. Copy the bytes out immediately.
- `mongoc_client_pool_pop` blocks forever on an exhausted pool: `MongoPool` sizes the pool itself (the URI's `maxPoolSize` is ignored), uses `try_pop`, and caps extra workers.
- `mongoc_client_command_simple` sends no write concern: writes go through `mongoc_client_write_command_with_opts`, Bison's own writes are always acknowledged, and a `writeConcernError` is a failure.
- libbson prints doubles with `%.20g` (`0.1` → `0.10000000000000000555`): `ExtendedJSON` rewrites them to the shortest round-trip form.
- `bson_new_from_json("[1]")` gives `{"0": 1}`: refuse a top-level array before parsing. libbson sorts regex options (`"mi"` → `"im"`).
- A streaming server monitor notices a pool's shutdown only every 500 ms, so `mongoc_client_pool_destroy` takes about that long: short-lived pools (Test Connection) use `serverMonitoringMode=poll`.
- The topology-changed callback's context must outlive `mongoc_client_pool_destroy` (`PoolHandle` releases the `TopologyWatcher` after it); finish the reachability stream at the start of `close()`, or shutdown reads as "unreachable".

**`mongodb+srv`**
- Resolve SRV and TXT records with dnssd (`DNSServiceQueryRecord`), not libresolv, so VPN and split DNS work.

**MCP socket and helper** (Deferred, ADR 0016. The app must not embed an unsandboxed `bison-mcp`)
- Use BSD `socket(AF_UNIX)` + `DispatchSource`, not `NWListener` (no peer credentials, and path overflow silently falls back to TCP).
- Set `SO_NOSIGPIPE`.
- `sun_path` is ≤ 104 bytes. The group ID is `<TEAMID>.tallhorn`.
- Verify peers with `LOCAL_PEERTOKEN` → `SecCodeCopyGuestWithAttributes(kSecGuestAttributeAudit)` → `SecCodeCheckValidity(kSecCSStrictValidate)` against the Team-ID requirement. `SecCodeCreateWithAuditToken` is not public. Link `libbsm`.
- The helper must never use `com.apple.security.inherit`.

**MCP results**
- A tool's `structuredContent` must match its `outputSchema`: Claude Code checks it and drops the whole result on any mismatch. `JSONSchema.object` rejects undeclared keys (right for arguments), so objects inside results use `Schemas.record` (members declared, more allowed). `Fixture.call` validates every test call's output, and a static test refuses strict result objects. Results with shared or user text (dashboards, saved queries, documents, tabs) go out through `ResultShaper.wrappedStructured`.
- A `DispatchSource` that was never resumed traps when it's released ("Release of an inactive object"): `ListeningSocket` creates its source only when it starts accepting, so a socket given up after the other address family failed to bind just closes. `LoopbackHTTPServer.stop()` returns once its sockets are closed, so a restart finds the port free.
- Redaction patterns match data, not Bison's own result members: `Redactor.redact(_:schema:)` skips the keys the output schema declares (a user's `*connection*` pattern once blanked `list_connections`).

**Activation**
- Activation is cooperative on macOS 14+, so bringing Bison forward from an MCP request is best effort. Always post a notification and include a `tallhorn://` link as well.
- The approval panel is a non-activating `NSPanel`. Never use `NSAlert.runModal`.

**Field names and files**
- Compare BSON field names by their UTF-8 bytes (`FieldName`), never with `String ==`, which treats canonically equivalent names as equal (and once turned a rename into an empty update).
- Under the sandbox, a file named in a URI (CA file, client certificate, SSH key) opens only through its security-scoped bookmark. Bookmarks resolve to `/private/var/…`; compare paths with `resolvingSymlinksInPath()`.

**Keychain**
- `keychain-access-groups` needs an embedded Developer ID provisioning profile, which the disk image embeds. Without one, macOS kills the app at launch.
- Always set `kSecUseDataProtectionKeychain`, to `true` or `false`: a query without it reaches both the login and the data-protection keychain (a cleanup of the one once deleted every password just saved in the other). A release build never reads the login keychain: any program can put an item there, an agent token included.

**Build and tests**
- Don't pass `SWIFT_VERSION=` to xcodebuild; it leaks into package targets.
- A build setting on xcodebuild's command line reaches every package target too. Signing settings there made the packages' resource bundles "require a development team", so `release.sh` sets `APP_SIGN_STYLE`, `APP_SIGN_IDENTITY` and `APP_PROFILE_SPECIFIER`, which `project.yml` hands to the app target only. An archive of the Bison scheme builds only the app: `bison-mcp` would want a development certificate that a GitHub Mac doesn't have.
- Don't name a package product after its binary target: Swift 6.4's `swift build` writes both to `lib<Name>.a` and stops ("Multiple commands produce"). SuiteKit's `OpenSSL` product carries the `COpenSSL` module for that reason.
- Don't spin the run loop in shared test helpers (like `snapshotHost`) beyond one short turn: MainActor tests that busy-wait with `Task.yield()` starve and hit their time limit under a full parallel run.
- Snapshot tests use `assertHostedSnapshot` (SuiteTestSupport): under load AppKit sometimes lays out a text field 1–2 pt off, so a mismatch is re-hosted up to 4 times with short pauses (only after a mismatch). Never record references while the machine is busy.
- Main-actor tests queue for the main actor, and in a full parallel BisonKit run that queue is about a minute long; a test's time limit counts the wait. Give BisonKit tests `.timeLimit(.minutes(3))`. `waitUntil` (BisonTestSupport) throws when its test is cancelled, so a test that runs out of time stops at the wait instead of going on to a step that can't finish (an unanswered host-key question) and hanging the whole run.
- View tests drive controls through `BisonUIViewTests/HostedControls.swift` (press by identifier or label, context menus, pop-ups, typing). Never press a segmented control through accessibility: its click tracking starts window-server event delivery, whose run-loop stops can end the test run partway through (it exits 0 with no summary). Use `selectSegment`. Let views update with `await settle(host)`, not a nested run loop.
- A typed-error `catch SomeError.someCase where …` that reassigns a `var` crashed the Swift 6.3 compiler in an async function (MandatoryAllocBoxToStack, signal 10): use a plain `catch` with `guard case`, and a `let` set on each path.
- Don't give an `async` function a default-argument closure that takes an isolated closure: it crashed the Swift 6.3 runtime ("freed pointer was not the last allocation"). Use an overload.
- URLSession's redirect delegate method in its `async` form crashes under Swift 6.4.2: use the one with a completion handler (`HTTPLatestReleaseClient`). URLSession also repeats a GET by itself when a server closes the connection without answering.
- A test that needs another language or region runs in a child process (an exit test, `TranslatedViews.swift`): the locale is fixed once a process has started.
- `TaskLocal.withValue` rethrows `any Error`: to keep a typed error, set who started a connect with `ConnectInitiator.run(as:_:)`.
- The sshd test harness (`TestSSHD`, `LocalSockets`, `.sshdAvailable`) lives in `SuiteTestSupport`, shared by SuiteSSH's and BisonKit's tests.
- Wait for state a fake can't publish with `waitWhile` (BisonTestSupport), never a bare `while … { await Task.yield() }`: the bare loop never ends when the test runs out of time, and hangs the run.
- macOS 27 draws a menu-style `Picker` without an `NSPopUpButton`, and its menu exists only while it's open. Tests read it through accessibility (`popUps(in:)`: set the model, check the value) and never open it, since that starts click tracking.
- For an address that never answers, tests connect to `127.0.0.2`: macOS 27 completes connections to a listener whose backlog is full.
- Hosted windows in tests set `isReleasedWhenClosed = false`, or closing one crashes the run (SIGSEGV).
- `NSWindow.beginSheet(_:)` without a completion handler imports as `async`; pass `{ _ in }` to begin one and go on.
- A `Mutex` can't be captured by a thread's closure (it's noncopyable): keep it in a small `final class` and capture that.
- Tests of features newer than the oldest supported server (MongoDB 4.4) take `.enabled(if: TestCluster.serverIsAtLeast(5))`.
- `TestTCPProxy` (SuiteTestSupport) takes a server away and brings it back on the same port, for reachability and reconnect tests.
- After a public initializer gains a parameter, an incremental `swift test` can link stale test objects ("Undefined symbols … init(…)"). Delete that test target's `.build/<arch>/debug/<Target>.build` and rebuild.
- Hardened runtime is Release-only. In Debug with ad-hoc signing it makes the UI-test runner refuse to load the test bundle ("different Team IDs").
- The app target sets `ENABLE_DEBUG_DYLIB: NO`. With Xcode's preview debug dylib, UI-test coverage of package code isn't recorded.
- **Coverage plumbing (don't "simplify" it):**
  - Xcode attributes a statically linked module's coverage to whichever bundle links it. `coverage-check.py` therefore groups by source path, unions line data across bundles and LCOV, and ignores anything outside `app/` or under `app/build/`.
  - Xcode's own merge of UI-test (app process) coverage is **non-deterministic**. `test.sh ui` clears `build/dd/Build/ProfileData` and the previous `build/UITests.profdata`/`.lcov`, then merges every per-process `.profraw` itself with `llvm-profdata` and exports `build/UITests.lcov`. A failed merge or export fails the run.
  - xccov leaves `BisonAXID/AXID.swift` out of the package-test result bundle (the UI-test bundle links that module too), although the package-test binaries measure it. The package tests therefore also export their own profile as `build/PackageTests.lcov` (every package `.xctest` bundle), and the gate reads both LCOV files.
  - The `BisonUITests` scheme (what `test.sh ui` runs) lists package modules in `coverageTargets` so the app's package code is instrumented. The `Bison` scheme gathers **no** coverage: Xcode instruments every build of a scheme whose Test action does (Run, `make build`, Release), which skews performance work and leaves `default.profraw` files behind.
  - UI tests quit the app with ⌘Q (`BisonAppDriver.quit`), not `terminate()`, so profiles are complete.
  - The UI-test target must not link UI code (only the `BisonAXID` constants module); two processes carrying the same code corrupts attribution.
  - The gate fails closed: a missing input, no measured lines, or a source file with code but no coverage data all fail it. "Code" means what LLVM measures (bodies, closures, instance stored-property initializers; not protocols, enums of cases or plain static constants). `test.sh swiftpm` passes `--universe packages`. `scripts/test_coverage_check.py` tests the gate itself.
  - `test.sh` fails when a package `.testTarget` is missing from the `BisonPackageTests` scheme in `project.yml`, since `test.sh` would never run it.
- `ActivationController` is deliberately not generic over `Clock`: the generic version crashed the Release (whole-module, universal) optimizer.
- **Snapshots render the same on every Mac:** `snapshotHost`'s window draws at 1x in sRGB (a Retina screen doubles every image; a P3 screen shifts colours), and the `BisonPackageTests` scheme pins the test process to US English, `TZ=UTC`, overlay scroll bars and no wallpaper tinting. SwiftPM can't pass those launch arguments, so under `test.sh swiftpm` a Mac with another region, scroll bar setting or wallpaper can show a few snapshot mismatches; another macOS version draws some SF Symbols slightly differently.
- **Snapshots:** host views in a real window (`snapshotHost` does this). Liquid Glass and the macOS 26 sidebar pane render blank offscreen, so snapshot material fallbacks and the sidebar content on its own. On macOS 27 the capture draws the sidebar pane, but loses its vibrancy: in full-window references the status dot and warning triangle are white, dark-mode names and icons almost black, and a selected row solid black (`flattenSelectionMaterials` puts a flat fill there). A real window shows all of them right; judge the sidebar's colours by its own snapshots or the running app. Always look at recorded PNGs before committing.
- **Accessibility identifiers:** a bare `.accessibilityIdentifier` on a container leaks to all its children. Use `.accessibilityContainer(id, label:)` for regions and plain identifiers only on leaf controls.
- `NSAppearance(named: .accessibilityHighContrast…)` returns plain Aqua in tests. Test appearance-to-variant mapping as a pure function.
- Swift Testing `.spec("ID")` is a custom trait (`SuiteTestSupport`). Integration tests need `.tags(.integration), .integrationOnly` (enabled by `SUITE_INTEGRATION=1`).
