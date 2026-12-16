---
name: bison-testing
description: How to write and run tests in the Bison repo so they meet the 95% coverage gate — unit (Swift Testing), functional/integration against a real mongod, snapshot, XCUITest end-to-end, MCP end-to-end, and performance tests; fakes, test clocks, tags, the E2E launch contract, and how to raise coverage meaningfully when the gate fails. Use whenever writing or fixing tests, when the coverage gate fails, when a test is flaky, or when deciding which test layer a behaviour belongs in.
---

# Testing in Bison

The policy is in `CLAUDE.md` → Testing policy. This skill is the how-to. For Swift Testing API details (traits, parameterized tests, `confirmation`, exit tests, migration from XCTest), load **`swift-testing-expert`**.

## Choose the layer

| Behaviour | Layer | Why |
|---|---|---|
| Pure logic: parse, diff, validate, infer, format, decide policy | **Unit** | Fast, exhaustive. Most of the coverage should come from here |
| Anything crossing libmongoc, GRDB, Keychain, sockets or the file system | **Functional** (`.integration`) | Fakes can't prove fidelity with the real system |
| How a component or screen looks, per state | **Snapshot** | Catches visual regressions and executes view code |
| A user flow in the real app | **E2E UI** (XCUITest) | Every user-facing SPEC ID needs one |
| Agent behaviour through the real helper | **E2E MCP** | Every tool × permission level |
| An NFR budget | **Performance** (XCTest `measure`) | Needs trend tracking |

Rule of thumb: if a bug would corrupt data or leak data, cover it at **two** layers.

## Unit tests (Swift Testing)

```swift
import Testing
@testable import BisonDomain

@Test("update writes only changed paths", .spec("EDT-03"))
func diffOnlyChangedPaths() throws {
    let original: BSONDocument = ["_id": .objectId(.fixture), "a": 1, "b": ["c": 2]]
    var edited = original
    edited["b.c"] = .int32(3)
    let update = try DocumentDiff(original: original, edited: edited).update
    #expect(update == ["$set": ["b.c": .int32(3)]])
}

@Test(arguments: BSONCorpus.validCases)          // parameterized over the official corpus
func roundTrip(_ c: BSONCorpus.Case) throws { … }
```

- **Name tests after behaviour**, not the method. One behaviour per test. Use `#require` for preconditions and `#expect` for assertions.
- **Tags:** `.spec("ID")` wherever a requirement applies, plus `.integration`, `.snapshot`, `.slow` as needed. Tags are defined once in `SuiteTestSupport/Tags.swift`.
- **No sleeping or real time.** Inject `any Clock<Duration>` and use `TestClock.advance(by:)`. For async events, use `confirmation(expectedCount:)` or await an `AsyncStream` with a time limit trait (`.timeLimit(.minutes(1))`).
- **Fakes, not mocks.** Use `FakeDatabaseClient` (scripted responses, records calls), `InMemoryKeychain`, `InMemoryAppDatabase`, `FakeApprovalPresenter`, `FakeWorkspaceRouter` and `FakeTunnel`, which live in `*TestSupport`. Add a fake when you add a client protocol, in the same change.
- **Parallel by default.** No shared mutable globals. Each test creates its own model and fakes.
- Don't add `@Suite` just for a display name; it slows compile a lot at scale. Use it only when you need a trait.
- **MainActor models:** mark the test `@MainActor`, or the whole file via the test target's default isolation.

## Functional tests (real mongod)

```swift
@Test(.tags(.integration, .spec("DOC-04")))
func keysetPagingIsStableUnderInserts() async throws {
    let cluster = try await TestCluster.shared(.replicaSet)      // started once per process
    try await cluster.withTemporaryDatabase { db in              // test_<uuid>, dropped afterwards
        try await db.seed("orders", count: 1_000)
        …
    }
}
```

- Mark integration tests `@Test(..., .tags(.integration), .integrationOnly)`. They run only when `SUITE_INTEGRATION=1` (`app/scripts/test.sh integration|all` sets it; with `swift test`, prefix it yourself; under xcodebuild use `TEST_RUNNER_SUITE_INTEGRATION=1`), so `test.sh unit` never starts MongoDB.
- Versions come from `BISON_TEST_MONGODB_VERSION` (`test.sh` passes it, and `BISON_TEST_MONGODB_URI`, on to the xcodebuild test runner). The default is 8.0.
- Servers start through the pinned runner, `app/scripts/mongodb-runner.sh` (`npm ci` of `app/scripts/mongodb-runner/package-lock.json`), as `test.sh`, `TestCluster` and `qa-env.sh` do. Never `npx` an unpinned `mongodb-runner`.
- **BSON fidelity:** round-trip every type through insert → find → decode → re-encode and compare the **bytes**.
- Always cover the failure paths:
  - wrong credentials
  - unreachable host (use `127.0.0.1:1`)
  - `maxTimeMS` exceeded
  - `Task` cancellation mid-cursor (assert that `$currentOp` no longer shows the op)
  - server errors mapped to `Problem`
- **Canary secret:** tests that save connections use the password `canary-<uuid>`. Afterwards, assert it appears nowhere in the data dir, the logs (`OSLogStore`), audit rows or exports.

## Snapshot tests

```swift
@MainActor
@Test("sidebar tree", .tags(.snapshot), .spec("UI-02"), arguments: SnapshotAppearance.allCases)
func sidebarTree(appearance: SnapshotAppearance) async {
    let model = await browsingModel()                     // drive the model into the state first
    withSnapshotTesting(record: snapshotRecordMode) {
        assertSnapshot(
            of: snapshotHost(SidebarView(model: model), size: CGSize(width: 280, height: 420), appearance: appearance),
            as: .image(perceptualPrecision: 0.98), named: appearance.rawValue)
    }
}
```

- Cover empty, loading, loaded and error states, in light and dark.
- `snapshotHost` (SuiteTestSupport) puts the view in a real, never-shown `NSWindow` and lets the run loop settle once. Without that, `List`, `ContentUnavailableView` and tab views render **blank**.
- **Liquid Glass can't be snapshotted.** Glass surfaces, including the macOS 26 sidebar pane and `.glass`/`.glassProminent` buttons, are composited by the window server and come out blank or transparent. Snapshot the material fallback (`ChromeStyle.material`) and the sidebar *content* view on its own, and check glass visually with `manual-qa`.
- If you assert inside a shared helper, pass `testName: #function` through it. Otherwise every file is named after the helper.
- **Always open the recorded PNGs and look at them before committing.** A blank or wrong reference makes the test assert the bug.
- Re-record with `app/scripts/test.sh snapshots` on an idle Mac: it re-records every snapshot test (`TEST_RUNNER_SNAPSHOT_RECORD=1`; recording reports each snapshot as a failure), then runs the unit tests against the new references. Look at every changed PNG, then commit them. References render the same on any Mac with the same macOS version (1x, sRGB, US English, UTC, overlay scroll bars, no wallpaper tint; see CLAUDE.md); after a macOS update, re-record once. For one test with SwiftPM: `SNAPSHOT_RECORD=1 swift test --package-path app/Packages/<Package> --filter <test>`. Locally, a first run records missing references; that run fails and the next one passes.

## E2E UI tests (XCUITest)

- Launch contract:
  ```swift
  app.launchEnvironment = [
      "BISON_UI_TEST": "1",
      "BISON_DATA_DIR": tmp,
      "BISON_TEST_MONGODB_URI": seededURI,
  ]
  ```
  Everything is isolated: an in-memory keychain, no update check (unless `BISON_LATEST_VERSION` is set), animations off.
- **Page objects** (`LauncherPage`, `WorkspacePage`, `QueryBarPage`, `DocumentEditorPage`, `ApprovalPanelPage`) wrap element queries. Tests read like the SPEC flow.
- **Find elements by accessibility identifier only**, using the `AXID` constants (the UI-test target imports `BisonUI`). Never find them by label text, which is localized.
- **Identifier pitfall:** a bare `.accessibilityIdentifier` on a container is copied onto every child and hides their own identifiers. Mark regions with `.accessibilityContainer(AXID…, label:)`, which adds `children: .contain` and a spoken label. Put plain identifiers only on leaf controls.
- Tag UI test classes with `// spec: UI-01, CONN-01` so `spec-coverage.sh` counts them.
- The accessibility audit test only skips known framework noise: NavigationSplitView's disabled, unlabeled structural groups without identifiers, window chrome (traffic lights) and elements outside the window (e.g. the Touch Bar). Never widen those exceptions to hide a real issue.
- Wait with `element.waitForExistence(timeout:)` or `XCTNSPredicateExpectation`. Never use `sleep`.
- Use the keyboard as users do: `app.typeKey("t", modifierFlags: .command)`. Use menus via `app.menuBars.menuItems["…"]`.
- Run `try app.performAccessibilityAudit()` in at least one test per screen.
- UI tests are XCTest, not Swift Testing.

## E2E MCP tests

- Spawn the built `Bison.app/Contents/MacOS/bison-mcp` with `Process`. Speak newline-delimited JSON-RPC.
- Cover both eras: legacy `initialize` and modern `_meta` requests.
- The policy table in `BisonMCPTests/PolicyMatrix.swift` is the source of truth. E2E runs a representative case for every tool × level and **all** of the security rows: redaction, forbidden operators, empty filters, allowlist, production caps.
- Approvals are answered through `XCUIApplication` (`ApprovalPanelPage.allow()` / `.deny()`). Also test the timeout (with a short QA override) and a client disconnect.
- Include a rogue peer: copy the helper, `codesign -f -s -` it, and expect the connection to be refused.

## Performance tests

- Use XCTest `measure(metrics: [XCTClockMetric(), XCTMemoryMetric(), XCTOSSignpostMetric(…)])` against seeded data.
- Set baselines per NFR in `docs/SPEC.md` §5.

## Running

```bash
app/scripts/test.sh unit | integration | ui | all | coverage | snapshots | swiftpm
swift test --package-path app/Packages/BisonKit --filter DocumentDiffTests      # one package, one suite
SUITE_INTEGRATION=1 swift test --package-path app/Packages/BisonKit --filter LiveCursorSessionIntegrationTests   # with mongod
xcodebuild test -project app/Bison.xcodeproj -scheme Bison -onlyUsePackageVersionsFromResolvedFile -only-testing:BisonUITests/QueryFlowTests     # one UI test class
python3 -m unittest discover -s app/scripts -p "test_*.py"                     # the scripts' own tests (the gate, test.sh, …)
```

`test.sh` fails when a package's `.testTarget` is missing from the `BisonPackageTests` scheme in `app/project.yml` (`scripts/check-test-scheme.py`), and regenerates the Xcode project whenever a file was added or removed.

## Coverage: when the gate fails

1. Get the numbers:
   ```bash
   app/scripts/coverage-check.py app/build/*.xcresult
   ```
   It prints each target and every file under 80%.
2. See the exact lines:
   ```bash
   xcrun xccov view --archive --file <abs path> app/build/Merged.xcresult | grep -n " 0: "
   ```
   Lines with count 0 were not executed.
3. For each uncovered region, ask **what behaviour it implements**, then test that behaviour at the lowest layer that can observe it. Error branches usually need a fake that throws, or a functional test that provokes the real error.
4. Code that is **unreachable** gets deleted. Code that is **untestable** as written gets refactored: extract the logic from the view or the C shim into a testable function.
5. Never:
   - write assertion-free tests to execute lines
   - add `// coverage:ignore`-style tricks
   - add exclusions to `app/scripts/coverage.json` without the user's explicit approval and a reason
   - lower thresholds

## Flaky tests

A flaky test is a bug, either in the test or the code. Reproduce it with `swift test --filter X` in a loop, or `-test-iterations 50 -run-tests-until-failure` in xcodebuild. The usual causes:
- real time instead of `TestClock`
- a shared database name
- ordering between concurrent tasks
- UI waits without `waitForExistence`

Fix the cause. Don't retry.
