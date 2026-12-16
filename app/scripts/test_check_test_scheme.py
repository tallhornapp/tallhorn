"""Tests for check-test-scheme.py: every package test target must run in the BisonPackageTests scheme (review H20).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-test-scheme.py"
APP = SCRIPT.parent.parent

spec = importlib.util.spec_from_file_location("check_test_scheme", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

PROJECT = """\
schemes:
  Bison:
    test:
      coverageTargets:
        - package: Kit/Engine   # coverage, not a test target
      targets:
        - BisonUITests
  BisonPackageTests:
    build:
      targets:
        Bison: [test]
    test:
      gatherCoverageData: true
      targets:
        - package: Kit/EngineTests
        # - package: Kit/CommentedTests
"""


class ManifestParsing(unittest.TestCase):
    def test_test_targets_are_read_across_lines(self):
        manifest = (
            'let package = Package(targets: [\n    .target(name: "Engine"),\n'
            '    .testTarget(name: "EngineTests", dependencies: ["Engine"]),\n'
            '    .testTarget(\n        name: "ScriptTests",\n        dependencies: []\n    ),\n'
            '    // .testTarget(name: "OldTests"),\n])\n'
        )
        self.assertEqual(check.test_targets(manifest), ["EngineTests", "ScriptTests"])

    def test_only_the_test_targets_of_the_named_scheme_count(self):
        self.assertEqual(check.scheme_test_targets(PROJECT), {"Kit/EngineTests"})
        self.assertEqual(check.scheme_test_targets(PROJECT, "Bison"), set())


class MissingTargets(unittest.TestCase):
    def app(self, directory: str, manifest: str) -> Path:
        app = Path(directory)
        (app / "project.yml").write_text(PROJECT.replace("Kit/", "BisonKit/"))
        for package in check.PACKAGES:
            (app / "Packages" / package).mkdir(parents=True)
            (app / "Packages" / package / "Package.swift").write_text(manifest if package == "BisonKit" else "")
        return app

    def test_a_test_target_left_out_of_the_scheme_fails_the_check(self):
        manifest = '.testTarget(name: "EngineTests"),\n.testTarget(name: "BisonScriptTests"),\n'
        with tempfile.TemporaryDirectory() as directory:
            app = self.app(directory, manifest)
            self.assertEqual(check.missing_targets(app), ["BisonKit/BisonScriptTests"])
            result = subprocess.run([sys.executable, str(SCRIPT), str(app)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("BisonKit/BisonScriptTests is not in project.yml's BisonPackageTests scheme", result.stdout)

    def test_a_complete_scheme_passes(self):
        with tempfile.TemporaryDirectory() as directory:
            app = self.app(directory, '.testTarget(name: "EngineTests"),\n')
            result = subprocess.run([sys.executable, str(SCRIPT), str(app)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_every_test_target_in_the_repository_runs_in_the_scheme(self):
        self.assertEqual(check.missing_targets(APP), [])


if __name__ == "__main__":
    unittest.main()
