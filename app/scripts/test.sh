#!/usr/bin/env bash
# Bison test runner. Run from anywhere.
#
#   test.sh unit          package tests (unit + snapshot), no real MongoDB — the fast inner loop [-only-testing:<Target>…]
#   test.sh integration   package tests including integration tests against a real mongod [-only-testing:<Target>…]
#   test.sh ui            XCUITest end-to-end suite (takes over mouse/keyboard while it runs)
#   test.sh all           integration + ui, then the merged coverage gate and spec coverage (the full gate)
#   test.sh coverage      re-run the coverage gate on existing results
#   test.sh snapshots     re-record every snapshot reference, then run the unit tests against them (CI's image only)
#   test.sh swiftpm       package tests + coverage gate through `swift test` alone (no Xcode test runner)
#
# Results: app/build/PackageTests.xcresult, app/build/UITests.xcresult
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$(dirname "$SCRIPTS")"
DD="build/dd"
PRETTY=(cat)
command -v xcbeautify >/dev/null && PRETTY=(xcbeautify --quiet)

# Packages resolve only to the versions in the committed Package.resolved
# (Bison.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/, tracked in git), never to the newest release.
PINNED=(-onlyUsePackageVersionsFromResolvedFile)

# Settings the test processes read. xcodebuild hands the test runner only TEST_RUNNER_-prefixed variables (prefix
# removed), so the ones set here are passed on that way.
FORWARDED=(BISON_TEST_MONGODB_URI BISON_TEST_MONGODB_VERSION BISON_QA_MONGODB_URI SNAPSHOT_RECORD)

# xcodegen's cache covers project.yml and the list of files, so this regenerates exactly when the project would
# differ (a new UI test file included), and is a no-op otherwise.
generate() { xcodegen generate --spec project.yml --use-cache >/dev/null; }

summary() { python3 "$SCRIPTS/xcresult-summary.py" "$1"; }

package_tests() { # $1 = 1 to enable integration tests; further arguments go to xcodebuild (e.g. -only-testing:…)
  local integration=$1 name status=0
  shift
  local -a forwarded=()
  for name in "${FORWARDED[@]}"; do
    [[ -z "${!name:-}" ]] || forwarded+=("TEST_RUNNER_$name=${!name}")
  done
  # A test target missing from the scheme would silently never run.
  python3 "$SCRIPTS/check-test-scheme.py" || return 1
  generate || return 1
  mkdir -p build
  rm -rf build/PackageTests.xcresult build/PackageTests.lcov "$DD/Build/ProfileData"
  # Timeouts turn a hung test into a named failure instead of a stalled run.
  env ${forwarded[@]+"${forwarded[@]}"} TEST_RUNNER_SUITE_INTEGRATION="$integration" \
    xcodebuild test -project Bison.xcodeproj -scheme BisonPackageTests "${PINNED[@]}" \
    -derivedDataPath "$DD" -resultBundlePath build/PackageTests.xcresult \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 120 \
    -maximum-test-execution-time-allowance 300 "$@" 2>&1 | tee build/PackageTests.raw.log | "${PRETTY[@]}" || status=$?
  summary build/PackageTests.xcresult || status=1
  export_package_coverage || status=1
  return $status
}

# xccov leaves a source file out of the result bundle when the UI-test bundle links it too (BisonAXID), although the
# package-test binaries measured it. So the gate also reads this run's profile as LCOV, exported from every test
# bundle. Like the UI export, each step must succeed.
export_package_coverage() {
  local profile file
  local -a binaries=()
  rm -f build/PackageTests.lcov
  profile=$(find "$DD/Build/ProfileData" -name Coverage.profdata 2>/dev/null | head -1)
  [[ -n "$profile" ]] || { echo "error: the package tests wrote no coverage profile" >&2; return 1; }
  while IFS= read -r -d '' file; do binaries+=(-object "$file"); done \
    < <(find "$DD/Build/Products/Debug" -maxdepth 4 -path '*/Debug/*.xctest/Contents/MacOS/*' \
      ! -path '*/BisonUITests.xctest/*' -type f -perm -u+x -print0)
  ((${#binaries[@]} > 0)) || { echo "error: no package test bundles to read coverage from" >&2; return 1; }
  xcrun llvm-cov export -format=lcov -ignore-filename-regex='/Tests/|/SourcePackages/' -instr-profile "$profile" \
    "${binaries[@]:1}" > build/PackageTests.lcov \
    || { rm -f build/PackageTests.lcov; echo "error: exporting the package coverage failed" >&2; return 1; }
}

# Re-records every snapshot reference, then runs the unit tests against the new ones. Run it on an idle Mac (other
# macOS versions render slightly differently), and look at every changed PNG before committing.
snapshot_tests() {
  local directory
  local -a targets=()
  for directory in Packages/*/Tests/*/__Snapshots__; do
    [[ -d "$directory" ]] && targets+=("-only-testing:$(basename "$(dirname "$directory")")")
  done
  ((${#targets[@]} > 0)) || { echo "no snapshot tests found" >&2; return 1; }
  echo "Re-recording the snapshots of ${#targets[@]} test targets…"
  # Recording reports every re-recorded snapshot as a failure, so only the second pass decides the result.
  SNAPSHOT_RECORD=1 package_tests 0 "${targets[@]}" || true
  echo "Running the unit tests against the new references…"
  SNAPSHOT_RECORD="" package_tests 0
}

ui_tests() {
  generate || return 1
  mkdir -p build
  rm -rf build/UITests.xcresult build/UITests.lcov build/UITests.profdata "$DD/Build/ProfileData"
  echo "Running UI tests — the app will take over the mouse and keyboard for a minute."
  local status=0 version="${BISON_TEST_MONGODB_VERSION:-8.0}"
  # Live-driver E2E tests browse the shared test replica set when one is running (they skip otherwise).
  local uri="${BISON_TEST_MONGODB_URI:-}"
  [[ -n "$uri" ]] || uri="$({ "$SCRIPTS/mongodb-runner.sh" ls 2>/dev/null || true; } \
    | sed -n "s/^bison-test-replset-${version//./_}: //p" | head -1)"
  env TEST_RUNNER_BISON_TEST_MONGODB_URI="$uri" \
    xcodebuild test -project Bison.xcodeproj -scheme BisonUITests "${PINNED[@]}" -derivedDataPath "$DD" \
    -resultBundlePath build/UITests.xcresult 2>&1 | "${PRETTY[@]}" || status=$?
  summary build/UITests.xcresult || status=1
  export_ui_coverage || status=1
  return $status
}

# Xcode writes one raw profile per app process under ProfileData but its own merge of them is flaky, so
# merge them ourselves and export per-line coverage for the app binary (LCOV) for coverage-check.py.
# Each step must succeed: the gate must never read an older profile or a partial export instead.
export_ui_coverage() {
  local binary="$DD/Build/Products/Debug/Tallhorn.app/Contents/MacOS/Tallhorn" file
  local -a profiles=()
  rm -f build/UITests.profdata build/UITests.lcov
  while IFS= read -r -d '' file; do profiles+=("$file"); done \
    < <(find "$DD/Build/ProfileData" -name '*.profraw' -print0 2>/dev/null)
  if ((${#profiles[@]} == 0)); then echo "no UI coverage profiles were written" >&2; return 1; fi
  xcrun llvm-profdata merge -sparse "${profiles[@]}" -o build/UITests.profdata \
    || { echo "error: merging the UI coverage profiles failed" >&2; return 1; }
  xcrun llvm-cov export -format=lcov -instr-profile build/UITests.profdata "$binary" > build/UITests.lcov \
    || { rm -f build/UITests.lcov; echo "error: exporting the UI coverage failed" >&2; return 1; }
}

coverage() {
  python3 "$SCRIPTS/coverage-check.py" build/PackageTests.xcresult build/UITests.xcresult \
    --lcov build/PackageTests.lcov --lcov build/UITests.lcov
}

stop_clusters() {
  { "$SCRIPTS/mongodb-runner.sh" ls 2>/dev/null || true; } | sed -n 's/^\(bison-test-[^:]*\):.*/\1/p' \
    | while read -r id; do
      "$SCRIPTS/mongodb-runner.sh" stop --id "$id" >/dev/null 2>&1 || true
    done
}

# Runs a command into build/<name>.log and prints the lines matching <pattern>. Returns the command's own exit status:
# the filter only trims output and never decides the result (a `cmd | grep || true` pipeline loses failures).
run_logged() {
  local name=$1 pattern=$2 code
  shift 2
  mkdir -p build
  "$@" > "build/$name.log" 2>&1 && code=0 || code=$?
  grep -E "$pattern" "build/$name.log" || true
  return "$code"
}

# The coverage gate's own tests (it must fail closed on empty, missing and partial inputs) and the other script tests.
gate_selftest() {
  run_logged gate-selftest "FAILED|Error|OK|Ran " python3 -m unittest discover -s scripts -p "test_*.py" \
    || { echo "error: the script self-tests failed"; return 1; }
}

# Localization: the tool's own tests, then the catalog/code/translations check (see Tools/BuildStrings).
strings_check() {
  local status=0
  run_logged strings-tests "error:|✘|Test run with" swift test --package-path Tools/BuildStrings \
    || { echo "error: BuildStrings tests failed"; status=1; }
  run_logged strings-check "^(error|✓)|build-strings:" swift run --package-path Tools/BuildStrings build-strings check \
    || status=1
  return $status
}

# Package tests + coverage gate through SwiftPM alone (no Xcode test runner or testmanagerd). A fallback for when
# xcodebuild testing is unavailable, e.g. while macOS waits for Automation Mode authentication.
swiftpm_tests() {
  local status=0
  strings_check || status=1
  gate_selftest || status=1
  python3 "$SCRIPTS/check-test-scheme.py" || status=1
  local -a lcovs=()
  for package in SuiteKit MongoKit BisonKit; do
    echo "== $package"
    local codecov file code
    local -a binaries=()
    codecov=$(dirname "$(swift test --package-path "Packages/$package" --show-codecov-path)")
    # A profile or a test bundle from an earlier run must never stand in for this one.
    rm -rf "$codecov/default.profdata" "Packages/$package/.build/debug/"*.xctest
    # TZ as the BisonPackageTests scheme sets it. SwiftPM can't pass the scheme's region, scroll bar and tinting
    # arguments, so on a Mac set up differently from CI's runner a few snapshots can differ here (never in `unit`/`all`).
    run_logged "$package-tests" "error:|✘|Test run with" \
      env SUITE_INTEGRATION=1 TZ=UTC swift test --package-path "Packages/$package" --enable-code-coverage \
      && code=0 || code=$?
    if ((code != 0)); then
      echo "error: $package tests failed (swift test exit $code); see build/$package-tests.log"
      status=1
      continue
    fi
    # One bundle per test module from Swift 6.4 on, one for the whole package before.
    while IFS= read -r -d '' file; do binaries+=(-object "$file"); done \
      < <(find -L "Packages/$package/.build/debug" -maxdepth 4 -path '*.xctest/Contents/MacOS/*' -type f -perm -u+x -print0)
    [[ -f "$codecov/default.profdata" ]] && ((${#binaries[@]} > 0)) || {
      echo "error: $package produced no coverage profile"
      status=1
      continue
    }
    xcrun llvm-cov export -format=lcov -ignore-filename-regex="/\.build/|/Tests/" -instr-profile "$codecov/default.profdata" \
      "${binaries[@]:1}" > "build/$package.lcov"
    lcovs+=(--lcov "build/$package.lcov")
  done
  # SwiftPM can't measure the app targets, so the source universe is the packages' (the full run reconciles all).
  python3 "$SCRIPTS/coverage-check.py" --universe packages ${lcovs[@]+"${lcovs[@]}"} || status=1
  return $status
}

main() {
  cd "$APP"
  case "${1:-}" in
    swiftpm) mkdir -p build; swiftpm_tests ;;
    unit) package_tests 0 "${@:2}" ;;
    integration) package_tests 1 "${@:2}" ;;
    ui) ui_tests ;;
    coverage) coverage ;;
    snapshots) snapshot_tests ;;
    all)
      local status=0
      package_tests 1 || status=1
      ui_tests || status=1
      coverage || status=1
      "$SCRIPTS/spec-coverage.sh" || status=1
      strings_check || status=1
      gate_selftest || status=1
      [[ "${KEEP_CLUSTERS:-0}" == 1 ]] || stop_clusters
      return $status ;;
    *) sed -n '2,12p' "${BASH_SOURCE[0]}"; return 2 ;;
  esac
}

# Sourcing this file (scripts/test_test_runner.py does) only defines the functions.
[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
