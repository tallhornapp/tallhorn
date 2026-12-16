"""Tests for build-cmongo.sh: a failed step stops the build (review M45) and --clean works on a fresh clone (L64).

The script is sourced, which defines its functions without building anything; tools are stubs on PATH.
Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "build-cmongo.sh"
CHECKSUM = "ab" * 32

STUBS = {
    # STUB_XCODEBUILD=fail exits 1; =empty succeeds without writing anything; otherwise creates -output.
    "xcodebuild": """#!/bin/sh
[ "${STUB_XCODEBUILD:-}" = fail ] && exit 1
[ "${STUB_XCODEBUILD:-}" = empty ] && exit 0
while [ $# -gt 0 ]; do [ "$1" = -output ] && mkdir -p "$2"; shift; done
""",
    "ditto": """#!/bin/sh
for last; do :; done
echo zip > "$last"
""",
    "swift": """#!/bin/sh
[ "${STUB_SWIFT:-}" = fail ] && exit 1
[ "${STUB_SWIFT:-}" = empty ] && exit 0
echo "$STUB_CHECKSUM"
""",
}


class BuildCMongo(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.work = Path(self.directory.name)
        bin_dir = self.work / "stub-bin"
        bin_dir.mkdir()
        for name, body in STUBS.items():
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755 | stat.S_IEXEC)
        self.env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "STUB_CHECKSUM": CHECKSUM,
                    "HOME": os.environ.get("HOME", str(self.work))}
        self.stage = self.work / "stage"
        (self.stage / "Headers").mkdir(parents=True)
        (self.stage / "libX.a").write_text("lib")
        self.out = self.work / "Vendor" / "CX.xcframework"
        self.out.parent.mkdir()

    def tearDown(self):
        self.directory.cleanup()

    def run_sh(self, script: str, **env: str) -> subprocess.CompletedProcess:
        command = f'source "{SCRIPT}"; {script}'
        return subprocess.run(["bash", "-c", command], env={**self.env, **env}, capture_output=True, text=True)

    def make(self, **env: str) -> subprocess.CompletedProcess:
        return self.run_sh(f'make_xcframework "{self.stage}" libX.a "{self.out}"; echo CONTINUED', **env)

    def test_the_xcframework_zip_and_checksum_are_written(self):
        result = self.make()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.out.is_dir())
        self.assertTrue(Path(f"{self.out}.zip").exists())
        self.assertEqual(Path(f"{self.out}.zip.sha256").read_text(), CHECKSUM + "\n")

    def test_a_failed_xcframework_stops_the_build(self):
        for failure in ("fail", "empty"):
            result = self.make(STUB_XCODEBUILD=failure)
            self.assertNotEqual(result.returncode, 0, failure)
            self.assertNotIn("CONTINUED", result.stdout, failure)
            self.assertFalse(Path(f"{self.out}.zip.sha256").exists(), failure)

    def test_a_missing_checksum_stops_the_build(self):
        for failure in ("fail", "empty"):
            result = self.make(STUB_SWIFT=failure)
            self.assertNotEqual(result.returncode, 0, failure)
            self.assertNotIn("CONTINUED", result.stdout, failure)
            self.assertFalse(Path(f"{self.out}.zip.sha256").exists(), failure)

    def test_make_xcframework_is_never_run_in_a_command_substitution(self):
        # Inside $(…) bash ignores `set -e`, so a failing step would go unnoticed.
        self.assertIsNone(re.search(r"\$\(\s*make_xcframework", SCRIPT.read_text()))

    def test_clean_works_on_a_fresh_clone(self):
        missing = self.work / "build" / "cmongo"
        result = self.run_sh(f'BUILD="{missing}"; SRC="$BUILD/src"; clean_build; echo CLEANED')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("CLEANED", result.stdout)

    def test_clean_keeps_only_the_downloaded_tarballs(self):
        build = self.work / "build" / "cmongo"
        (build / "stamps").mkdir(parents=True)
        (build / "src" / "openssl-3.5.8").mkdir(parents=True)
        (build / "src" / "openssl-3.5.8.tar.gz").write_text("tarball")
        result = self.run_sh(f'BUILD="{build}"; SRC="$BUILD/src"; clean_build')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(p.name for p in build.iterdir()), ["src"])
        self.assertEqual(sorted(p.name for p in (build / "src").iterdir()), ["openssl-3.5.8.tar.gz"])


if __name__ == "__main__":
    unittest.main()
