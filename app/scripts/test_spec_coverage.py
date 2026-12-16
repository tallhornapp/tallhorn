"""Tests for spec-coverage.sh: every MVP requirement in SPEC.md needs a tagged test (review M44).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "spec-coverage.sh"

SPEC = """\
| ID | Requirement | Tag |
|---|---|---|
| CONN-01 | Paste a URI. | M |
| CONN-02 | Folders. | 1 |
| DSH-01 | Dashboards are files \\| shareable. | M/1 |
| DSH-02 | Widgets. | M (internal) / 1 (UI) |
| MCP-10 | The stdio helper. | Deferred (Direct) |
| MCP-11 | Later. | L |

| ID | Requirement |
|---|---|
| NFR-01 | Memory stays under 400 MB. |
"""


class SpecCoverage(unittest.TestCase):
    def run_script(self, tests: dict[str, str]) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "SPEC.md").write_text(SPEC)
            for name, body in tests.items():
                path = root / "Tests" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(body)
            return subprocess.run(["bash", str(SCRIPT), str(root / "SPEC.md"), str(root / "Tests")],
                                  capture_output=True, text=True)

    def test_every_mvp_requirement_with_a_test_passes(self):
        result = self.run_script({
            "A.swift": '@Test(.spec("CONN-01")) func a() {}\n@Test(.spec("DSH-01", "XYZ-9")) func b() {}\n',
            "UITests/FlowUITests.swift": "// spec: DSH-02\n",
        })
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("SPEC requirements with tests: 3 / 7", result.stdout)
        self.assertIn("XYZ-9", result.stdout)  # tagged but not in SPEC.md: reported, not fatal

    def test_an_mvp_requirement_of_any_area_without_a_test_fails(self):
        result = self.run_script({"A.swift": '@Test(.spec("CONN-01", "DSH-01")) func a() {}\n'})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("MISSING tests for MVP requirement DSH-02", result.stdout)

    def test_only_mvp_tags_are_required(self):
        result = self.run_script({"A.swift": '@Test(.spec("CONN-01", "DSH-01", "DSH-02")) func a() {}\n'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for id in ("CONN-02", "MCP-10", "MCP-11", "NFR-01"):
            self.assertNotIn(id, result.stdout)

    def test_the_repository_spec_is_parsed(self):
        result = subprocess.run(["bash", str(SCRIPT)], capture_output=True, text=True)
        self.assertIn(result.returncode, (0, 1), result.stderr)
        total = int(result.stdout.split("SPEC requirements with tests: ")[1].split(" / ")[1].split()[0])
        self.assertGreater(total, 100)


if __name__ == "__main__":
    unittest.main()
