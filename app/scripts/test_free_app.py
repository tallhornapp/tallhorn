"""Nothing in the app is for sale (FREE-01): no purchase text in any language, no purchase code, no purchase key.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import json
import re
import subprocess
import unittest
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
LANGUAGES = sorted((APP / "Localizations").glob("*.json"))
# However it's written: `@_exported import`, `internal import`, `import struct StoreKit.Product`, `import StoreKitTest`.
PURCHASE_IMPORT = re.compile(
    r"^\s*(@\w+(\([^)]*\))?\s+)*(\w+\s+)?import\s+(\w+\s+)?(StoreKit|RevenueCat|SuiteLicensing)", re.MULTILINE)


def tracked(pattern: str) -> list[Path]:
    """The app's own files that match, as git lists them: no package checkout or build output."""
    listed = subprocess.run(["git", "ls-files", "--", pattern], cwd=APP, capture_output=True, text=True, check=True)
    return [APP / line for line in listed.stdout.splitlines() if (APP / line).exists()]


class FreeApp(unittest.TestCase):
    def test_every_language_drops_the_pro_strings(self):
        self.assertEqual(len(LANGUAGES), 36)
        for path in LANGUAGES:
            text = path.read_text(encoding="utf-8")
            strings = json.loads(text)
            with self.subTest(language=path.stem):
                self.assertNotIn("pro", strings)
                self.assertNotIn("bisonPro", strings["bisonScenes"])
                self.assertNotRegex(text, r"RevenueCat|Tallhorn\s+Pro\b")

    def test_every_privacy_line_is_one_sentence(self):
        for path in LANGUAGES:
            line = json.loads(path.read_text(encoding="utf-8"))["settingsRoot"]["collectsNoUsageData"]
            with self.subTest(language=path.stem):
                self.assertIn("Tallhorn", line)
                if path.stem == "th":  # Thai writes no full stop
                    self.assertTrue(line.endswith("การใช้งาน"), line)
                else:
                    self.assertRegex(line, r"^[^.。।]+[.。।]$")

    def test_every_way_to_import_a_purchase_framework_is_seen(self):
        for line in (
            "import StoreKit", "@_exported import StoreKit", "@preconcurrency internal import StoreKit",
            "internal import StoreKit", "import struct StoreKit.Product", "import StoreKitTest",
            "@_spi(Internal) import RevenueCat", "private import RevenueCatUI", "import SuiteLicensing",
        ):
            with self.subTest(line=line):
                self.assertRegex(f"import Foundation\n{line}\n", PURCHASE_IMPORT)
        for line in ("import SuiteStorage", "// No import of StoreKit is left", "let important = StoreKitFree()"):
            with self.subTest(line=line):
                self.assertNotRegex(line, PURCHASE_IMPORT)

    def test_no_source_imports_a_purchase_framework(self):
        sources = tracked("*.swift")
        self.assertGreater(len(sources), 300)
        found = [str(path.relative_to(APP)) for path in sources if PURCHASE_IMPORT.search(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [])

    def test_the_project_has_no_purchase_key_or_storekit_file(self):
        for path in (APP / "project.yml", APP / "Apps/Bison/Info.plist"):
            found = re.findall(r"(?i)\S*(?:revenue_?cat|storekit)\S*", path.read_text(encoding="utf-8"))
            self.assertEqual(found, [], path.name)
        self.assertEqual(tracked("*.storekit"), [])


if __name__ == "__main__":
    unittest.main()
