"""Everything the app registers or saves on a Mac is named after Tallhorn (ADR 0023). Code names may still say Bison.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import re
import subprocess
import unittest
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
# The app's old ID and the old reverse-DNS names, wherever they stand. Split, so that this file doesn't match itself.
OLD_IDENTIFIER = re.compile("use" + r"bison|com\." + "bison")
# A raw string (#"…"#) may hold quotes, so it's taken whole, before the plain ones are looked for.
LITERAL = re.compile(r'(#+)"(.*?)"\1|"((?:[^"\\\n]|\\.)*)"')
# `bison.dashboard`, `bison://`, `Bison.sqlite`, `bison-export`, `_bison_omitted` and a bare "Bison" are names on a Mac.
# The Debug-only launch hooks (BISON_QA) and the keys of the strings ("bisonURL.malformed") aren't.
OLD_NAME = re.compile(r"(?<![A-Za-z])(?!BISON_[A-Z])(?i:bison)(?=$|[^A-Za-z])")
STRING_KEY = re.compile(r'localized:\s*"[^"]*"')


def tracked(*patterns: str) -> list:
    listed = subprocess.run(["git", "ls-files", "--", *patterns], cwd=APP, capture_output=True, text=True, check=True)
    return [APP / line for line in listed.stdout.splitlines() if (APP / line).is_file()]


def old_names(source: str) -> list:
    """The string literals of Swift code that use the app's old name."""
    code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("//"))
    literals = (raw or plain for _, raw, plain in LITERAL.findall(STRING_KEY.sub("", code)))
    return [text for text in literals if OLD_NAME.search(text)]


class AppNames(unittest.TestCase):
    def test_the_search_sees_every_shape_of_an_old_name(self):
        for text in ("bison.dashboard", "bison://tab/x", "Bison.sqlite", ".x.bison-export", "_bison_omitted", "Bison",
                     "bison-agent-activity.csv", "Bison-QA", "Can't open Bison"):
            with self.subTest(text=text):
                self.assertEqual(old_names(f'let name = "{text}"'), [text])
                json = '{ "format": "' + text + '" }'
                self.assertEqual(old_names(f'let json = #"{json}"#, other = "x"'), [json])
        for line in ('String(localized: "bisonURL.malformed")', 'String(\n    localized: "mainWindow.bison", x)',
                     'environment["BISON_QA"]', 'let x = "__bisonHost"', "// the \"Bison\" of old",
                     'let name = "Tallhorn.sqlite"', "import BisonDomain"):
            with self.subTest(line=line):
                self.assertEqual(old_names(line), [])

    def test_no_file_holds_an_old_identifier(self):
        files = tracked("*.swift", "*.yml", "*.plist", "*.entitlements", "*.sh", "*.py", "*.xcconfig", "*.json")
        self.assertGreater(len(files), 300)
        for path in files:
            with self.subTest(file=str(path.relative_to(APP))):
                self.assertNotRegex(path.read_text(encoding="utf-8"), OLD_IDENTIFIER)

    def test_no_string_in_the_app_uses_the_old_name(self):
        sources = [path for path in tracked("Packages/*/Sources/**/*.swift", "Apps/Bison/*.swift")
                   if "TestSupport" not in str(path)]
        self.assertGreater(len(sources), 150)
        for path in sources:
            with self.subTest(file=str(path.relative_to(APP))):
                self.assertEqual(old_names(path.read_text(encoding="utf-8")), [])


if __name__ == "__main__":
    unittest.main()
