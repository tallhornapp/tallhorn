"""Tests for test.sh: its functions run against stub tools (xcodebuild, xcodegen, xcrun) in a scratch directory.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

TEST_SH = Path(__file__).resolve().parent / "test.sh"

STUBS = {
    # Records every call (arguments and the TEST_RUNNER_ variables it was given).
    "xcodebuild": """#!/bin/sh
{ printf 'XCODEBUILD'; for a in "$@"; do printf ' %s' "$a"; done; printf '\\n'
  env | grep '^TEST_RUNNER_' | sort | sed 's/^/  ENV /'; } >> "$STUB_LOG"
echo "stub xcodebuild output"
""",
    "xcodegen": """#!/bin/sh
echo "XCODEGEN $*" >> "$STUB_LOG"
""",
    # llvm-profdata merge writes -o; llvm-cov export prints LCOV. STUB_FAIL=merge|export makes that step fail.
    "xcrun": """#!/bin/sh
echo "XCRUN $*" >> "$STUB_LOG"
case "$1" in
  llvm-profdata)
    [ "${STUB_FAIL:-}" = merge ] && exit 1
    while [ $# -gt 0 ]; do [ "$1" = -o ] && echo fresh > "$2"; shift; done ;;
  llvm-cov)
    echo "SF:partial"
    [ "${STUB_FAIL:-}" = export ] && exit 1
    echo "end_of_record" ;;
esac
exit 0
""",
}


class TestRunner(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.work = Path(self.directory.name)
        bin_dir = self.work / "stub-bin"
        bin_dir.mkdir()
        for name, body in STUBS.items():
            path = bin_dir / name
            path.write_text(body)
            path.chmod(path.stat().st_mode | stat.S_IEXEC)
        self.log = self.work / "stub.log"
        self.env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "STUB_LOG": str(self.log),
            "HOME": os.environ.get("HOME", str(self.work)),
        }

    def tearDown(self):
        self.directory.cleanup()

    def run_sh(self, script: str, **env: str) -> subprocess.CompletedProcess:
        """Sources test.sh, moves to the scratch directory and runs `script` there."""
        command = f'source "{TEST_SH}"; PRETTY=(cat); cd "{self.work}"; {script}'
        return subprocess.run(["bash", "-c", command], env={**self.env, **env}, capture_output=True, text=True)

    def calls(self, tool: str) -> list[str]:
        if not self.log.exists():
            return []
        return [line for line in self.log.read_text().splitlines() if line.startswith(tool)]

    def xcodebuild_runs(self) -> list[list[str]]:
        """Each xcodebuild call: its argument line followed by its TEST_RUNNER_ variables."""
        runs: list[list[str]] = []
        for line in self.log.read_text().splitlines():
            if line.startswith("XCODEBUILD"):
                runs.append([line])
            elif line.startswith("  ENV ") and runs:
                runs[-1].append(line[6:])
        return runs

    # M43: a failed merge or export must fail the UI coverage step, never leave older data for the gate.

    def profiles(self, stale: bool = True) -> None:
        data = self.work / "build/dd/Build/ProfileData/run"
        data.mkdir(parents=True)
        (data / "app.profraw").write_text("raw")
        if stale:
            (self.work / "build/UITests.profdata").write_text("stale")
            (self.work / "build/UITests.lcov").write_text("SF:stale\n")

    def test_a_failed_profile_merge_fails_the_ui_coverage_export(self):
        self.profiles()
        result = self.run_sh("if export_ui_coverage; then echo EXPORTED; else echo FAILED; fi", STUB_FAIL="merge")
        self.assertIn("FAILED", result.stdout, result.stderr)
        self.assertEqual(self.calls("XCRUN llvm-cov"), [], "the export must not run on a stale profile")
        self.assertFalse((self.work / "build/UITests.profdata").exists())
        self.assertFalse((self.work / "build/UITests.lcov").exists())

    def test_a_failed_export_leaves_no_partial_lcov(self):
        self.profiles()
        result = self.run_sh("if export_ui_coverage; then echo EXPORTED; else echo FAILED; fi", STUB_FAIL="export")
        self.assertIn("FAILED", result.stdout, result.stderr)
        self.assertFalse((self.work / "build/UITests.lcov").exists())

    def test_a_successful_export_writes_fresh_coverage(self):
        self.profiles()
        result = self.run_sh("export_ui_coverage && echo EXPORTED")
        self.assertIn("EXPORTED", result.stdout, result.stderr)
        self.assertEqual((self.work / "build/UITests.profdata").read_text(), "fresh\n")
        self.assertIn("end_of_record", (self.work / "build/UITests.lcov").read_text())

    def test_ui_tests_delete_a_stale_profile_before_running(self):
        self.profiles()
        self.run_sh("ui_tests || true", STUB_FAIL="merge", BISON_TEST_MONGODB_URI="mongodb://127.0.0.1:1")
        self.assertFalse((self.work / "build/UITests.profdata").exists())
        self.assertFalse((self.work / "build/UITests.lcov").exists())

    # xccov leaves BisonAXID out of the package results, so the gate also reads the package tests' profile as LCOV.

    def package_bundles(self, profile: bool = True) -> None:
        products = self.work / "build/dd/Build/Products/Debug"
        for name in ("SuiteUITests", "BisonUIViewTests"):
            binary = products / f"{name}.xctest/Contents/MacOS/{name}"
            binary.parent.mkdir(parents=True)
            binary.write_text("binary")
            binary.chmod(0o755)
        runner = products / "BisonUITests-Runner.app/Contents/PlugIns/BisonUITests.xctest/Contents/MacOS/BisonUITests"
        runner.parent.mkdir(parents=True)
        runner.write_text("binary")
        runner.chmod(0o755)
        if profile:
            data = self.work / "build/dd/Build/ProfileData/device"
            data.mkdir(parents=True)
            (data / "Coverage.profdata").write_text("profile")

    def test_the_package_coverage_export_reads_every_package_test_bundle(self):
        self.package_bundles()
        result = self.run_sh("export_package_coverage && echo EXPORTED")
        self.assertIn("EXPORTED", result.stdout, result.stderr)
        [export] = self.calls("XCRUN llvm-cov")
        self.assertIn("-instr-profile build/dd/Build/ProfileData/device/Coverage.profdata", export)
        products = "build/dd/Build/Products/Debug"
        self.assertIn(f"{products}/SuiteUITests.xctest/Contents/MacOS/SuiteUITests", export)
        self.assertIn(f"{products}/BisonUIViewTests.xctest/Contents/MacOS/BisonUIViewTests", export)
        self.assertNotIn("BisonUITests.xctest", export, "the UI-test bundle measures nothing of the packages")
        self.assertIn("end_of_record", (self.work / "build/PackageTests.lcov").read_text())

    def test_the_package_coverage_export_fails_without_a_profile(self):
        self.package_bundles(profile=False)
        (self.work / "build").mkdir(exist_ok=True)
        (self.work / "build/PackageTests.lcov").write_text("SF:stale\n")
        result = self.run_sh("if export_package_coverage; then echo EXPORTED; else echo FAILED; fi")
        self.assertIn("FAILED", result.stdout, result.stderr)
        self.assertEqual(self.calls("XCRUN llvm-cov"), [])
        self.assertFalse((self.work / "build/PackageTests.lcov").exists())

    def test_a_failed_package_coverage_export_leaves_no_partial_lcov(self):
        self.package_bundles()
        result = self.run_sh("if export_package_coverage; then echo EXPORTED; else echo FAILED; fi", STUB_FAIL="export")
        self.assertIn("FAILED", result.stdout, result.stderr)
        self.assertFalse((self.work / "build/PackageTests.lcov").exists())

    def test_package_tests_delete_an_earlier_profile_before_running(self):
        self.package_bundles()
        self.run_sh("package_tests 0 || true")
        self.assertFalse((self.work / "build/dd/Build/ProfileData").exists())
        self.assertEqual(self.calls("XCRUN llvm-cov"), [], "an earlier run's profile must never be exported")

    def test_the_gate_reads_both_lcov_exports(self):
        body = TEST_SH.read_text().split("\ncoverage()", 1)[1].split("\n}", 1)[0]
        self.assertIn("--lcov build/PackageTests.lcov", body)
        self.assertIn("--lcov build/UITests.lcov", body)

    def test_coverage_is_defined_once(self):
        # A second definition silently replaced the first, which then looked maintained but never ran.
        self.assertEqual(TEST_SH.read_text().count("\ncoverage()"), 1)

    # L62: the project is regenerated whenever its file list may have changed.

    def test_the_project_is_regenerated_even_when_newer_than_project_yml(self):
        (self.work / "project.yml").write_text("name: X\n")
        (self.work / "Bison.xcodeproj").mkdir()
        os.utime(self.work / "project.yml", (1, 1))
        result = self.run_sh("generate")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("XCODEGEN"), ["XCODEGEN generate --spec project.yml --use-cache"])

    # L63 + L60 + M46 + L57: what package_tests hands xcodebuild.

    def test_package_tests_work_without_a_build_directory(self):
        self.run_sh("package_tests 0 || true")
        self.assertIn("stub xcodebuild output", (self.work / "build/PackageTests.raw.log").read_text())

    def test_package_tests_forward_settings_to_the_test_runner(self):
        self.run_sh("package_tests 1 || true", BISON_TEST_MONGODB_VERSION="7.0", SNAPSHOT_RECORD="1")
        [run] = self.xcodebuild_runs()
        self.assertIn("-scheme BisonPackageTests", run[0])
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", run[0])
        self.assertIn("TEST_RUNNER_BISON_TEST_MONGODB_VERSION=7.0", run)
        self.assertIn("TEST_RUNNER_SNAPSHOT_RECORD=1", run)
        self.assertIn("TEST_RUNNER_SUITE_INTEGRATION=1", run)
        self.assertFalse(any(v.startswith("TEST_RUNNER_BISON_TEST_MONGODB_URI") for v in run), "unset stays unset")

    def test_ui_tests_use_pinned_packages(self):
        self.run_sh("ui_tests || true", BISON_TEST_MONGODB_URI="mongodb://127.0.0.1:1")
        [run] = self.xcodebuild_runs()
        self.assertIn("-scheme BisonUITests ", run[0])
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile", run[0])
        self.assertIn("TEST_RUNNER_BISON_TEST_MONGODB_URI=mongodb://127.0.0.1:1", run)

    # L60: `test.sh snapshots` re-records, then checks the unit tests against the new references.

    def test_snapshots_mode_records_then_verifies(self):
        for target in ("SuiteKit/Tests/SuiteUITests", "BisonKit/Tests/BisonUIViewTests"):
            (self.work / "Packages" / target / "__Snapshots__").mkdir(parents=True)
        (self.work / "Packages/BisonKit/Tests/BisonDomainTests").mkdir(parents=True)
        self.run_sh("snapshot_tests || true", SNAPSHOT_RECORD="1")
        record, verify = self.xcodebuild_runs()
        self.assertIn("TEST_RUNNER_SNAPSHOT_RECORD=1", record)
        self.assertIn("-only-testing:SuiteUITests", record[0])
        self.assertIn("-only-testing:BisonUIViewTests", record[0])
        self.assertNotIn("BisonDomainTests", record[0])
        self.assertNotIn("TEST_RUNNER_SNAPSHOT_RECORD=1", verify)
        self.assertNotIn("-only-testing", verify[0])

    # A run may name only the test targets a change needs.

    def test_unit_and_integration_pass_test_selections_to_xcodebuild(self):
        (self.work / "Packages").mkdir()
        for mode, flag in (("unit", "TEST_RUNNER_SUITE_INTEGRATION=0"), ("integration", "TEST_RUNNER_SUITE_INTEGRATION=1")):
            self.log.unlink(missing_ok=True)
            self.run_sh(f'APP="$PWD"; main {mode} -only-testing:BisonDomainTests -only-testing:BSONCoreTests || true')
            [run] = self.xcodebuild_runs()
            self.assertIn("-scheme BisonPackageTests", run[0])
            self.assertIn("-only-testing:BisonDomainTests -only-testing:BSONCoreTests", run[0])
            self.assertIn(flag, run)

    def test_unit_without_a_selection_runs_every_package_test(self):
        self.run_sh('APP="$PWD"; main unit || true')
        [run] = self.xcodebuild_runs()
        self.assertNotIn("-only-testing", run[0])

    def test_swiftpm_reads_coverage_from_every_bundle_this_run_built(self):
        # Swift 6.4 makes a bundle per test module, earlier versions one per package.
        stale = self.work / "Packages/SuiteKit/.build/debug/GoneTests.xctest/Contents/MacOS/GoneTests"
        stale.parent.mkdir(parents=True)
        stale.write_text("binary")
        stale.chmod(0o755)
        swift = """
            strings_check() { :; }; gate_selftest() { :; }; python3() { :; }
            swift() {
              local out="$3/.build/debug" name
              case "$*" in *--show-codecov-path*) echo "$out/codecov/x.json"; return ;; esac
              for name in FirstTests SecondTests; do
                mkdir -p "$out/$name.xctest/Contents/MacOS" "$out/codecov"
                echo binary > "$out/$name.xctest/Contents/MacOS/$name"
                chmod +x "$out/$name.xctest/Contents/MacOS/$name"
              done
              echo profile > "$out/codecov/default.profdata"
            }
            env() { while [[ "$1" == *=* ]]; do shift; done; "$@"; }
        """
        result = self.run_sh(f"{swift}\nswiftpm_tests && echo PASSED")
        self.assertIn("PASSED", result.stdout, result.stdout + result.stderr)
        exports = self.calls("XCRUN llvm-cov")
        self.assertEqual(len(exports), 3)
        for package, export in zip(("SuiteKit", "MongoKit", "BisonKit"), exports):
            for name in ("FirstTests", "SecondTests"):
                self.assertIn(f"Packages/{package}/.build/debug/{name}.xctest/Contents/MacOS/{name}", export)
            self.assertNotIn("GoneTests", export)
            self.assertIn("end_of_record", (self.work / f"build/{package}.lcov").read_text())

    def test_unknown_modes_print_the_usage(self):
        result = subprocess.run(["bash", str(TEST_SH), "nope"], capture_output=True, text=True, env=self.env)
        self.assertEqual(result.returncode, 2)
        self.assertIn("test.sh snapshots", result.stdout)
        self.assertIn("test.sh swiftpm", result.stdout)


if __name__ == "__main__":
    unittest.main()
