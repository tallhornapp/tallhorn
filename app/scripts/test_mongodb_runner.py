"""MongoDB for tests and QA comes from the pinned mongodb-runner only (review M47).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
APP = SCRIPTS.parent
WRAPPER = SCRIPTS / "mongodb-runner.sh"
PINS = SCRIPTS / "mongodb-runner"
USERS = [
    SCRIPTS / "test.sh",
    APP / "Packages/MongoKit/Sources/MongoTestSupport/TestCluster.swift",
    APP.parent / ".claude/skills/manual-qa/scripts/qa-env.sh",
]

NPM = """#!/bin/sh
echo "npm $*" >> "$STUB_LOG"
[ "$1" = ci ] || exit 1
prefix=$3
mkdir -p "$prefix/node_modules/.bin"
printf '#!/bin/sh\\necho "pinned runner $*"\\n' > "$prefix/node_modules/.bin/mongodb-runner"
chmod +x "$prefix/node_modules/.bin/mongodb-runner"
"""


class PinnedRunner(unittest.TestCase):
    def test_the_lockfile_pins_every_package(self):
        package = json.loads((PINS / "package.json").read_text())
        lock = json.loads((PINS / "package-lock.json").read_text())
        version = package["dependencies"]["@mongodb-js/mongodb-runner"]
        self.assertRegex(version, r"^\d+\.\d+\.\d+$", "an exact version, not a range")
        self.assertEqual(lock["packages"][""]["dependencies"], package["dependencies"])
        self.assertEqual(lock["packages"]["node_modules/@mongodb-js/mongodb-runner"]["version"], version)
        for name, entry in lock["packages"].items():
            if not name:
                continue
            self.assertTrue(entry["resolved"].startswith("https://registry.npmjs.org/"), name)
            self.assertTrue(entry["integrity"].startswith("sha512-"), name)
            self.assertFalse(entry.get("hasInstallScript", False), f"{name} runs an install script")

    def test_nothing_starts_an_unpinned_runner(self):
        # `npx [-y] @mongodb-js/mongodb-runner …` in a shell script, or the package name as a Swift argument.
        unpinned = re.compile(r'npx\s+(?:-\S+\s+)*@?[\w./-]*mongodb-runner|"@mongodb-js/mongodb-runner"')
        for path in USERS:
            source = path.read_text()
            self.assertIsNone(unpinned.search(source), path.name)
            self.assertIn("mongodb-runner.sh", source, path.name)


class Wrapper(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        root = Path(self.directory.name)
        self.scripts = root / "app" / "scripts"
        shutil.copytree(PINS, self.scripts / "mongodb-runner")
        shutil.copy2(WRAPPER, self.scripts / "mongodb-runner.sh")
        bin_dir = root / "stub-bin"
        bin_dir.mkdir()
        (bin_dir / "npm").write_text(NPM)
        (bin_dir / "npm").chmod(0o755)
        self.log = root / "npm.log"
        self.home = root / "home"
        self.home.mkdir()
        self.env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "STUB_LOG": str(self.log), "HOME": str(self.home)}

    def tearDown(self):
        self.directory.cleanup()

    def run_wrapper(self, *arguments: str, env: dict | None = None) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(self.scripts / "mongodb-runner.sh"), *arguments],
                              env=env or self.env, capture_output=True, text=True)

    def npm_calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_the_pinned_install_runs_once_and_is_reused(self):
        first = self.run_wrapper("ls")
        second = self.run_wrapper("start", "--id", "x")
        self.assertEqual(first.stdout, "pinned runner ls\n", first.stderr)
        self.assertEqual(second.stdout, "pinned runner start --id x\n", second.stderr)
        [install] = self.npm_calls()
        self.assertTrue(install.startswith("npm ci --prefix "), install)
        self.assertIn("--ignore-scripts", install)
        self.assertTrue((self.scripts.parent / "build/mongodb-runner/package-lock.json").exists())

    def test_a_changed_lockfile_is_installed_again(self):
        self.run_wrapper("ls")
        lock = self.scripts / "mongodb-runner" / "package-lock.json"
        lock.write_text(lock.read_text() + "\n")
        self.run_wrapper("ls")
        self.assertEqual(len(self.npm_calls()), 2)

    def test_the_runner_state_directory_exists_on_a_fresh_machine(self):
        # mongodb-runner's `ls` fails with ENOENT until its state directory exists (CI's first run).
        result = self.run_wrapper("ls")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / ".mongodb/runner2").is_dir())

    def test_a_missing_npm_is_reported(self):
        result = self.run_wrapper("ls", env={"PATH": "/usr/bin:/bin", "HOME": str(self.home)})
        self.assertEqual(result.returncode, 1)
        self.assertIn("npm not found", result.stderr)


if __name__ == "__main__":
    unittest.main()
