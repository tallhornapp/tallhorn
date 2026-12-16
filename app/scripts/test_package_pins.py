"""The app builds only with the package versions pinned in its tracked Package.resolved (review M46).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import importlib.util
import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
APP = SCRIPTS.parent
RESOLVED = APP / "Bison.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

spec = importlib.util.spec_from_file_location("acknowledgements", SCRIPTS / "acknowledgements.py")
acknowledgements = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acknowledgements)


def pins(path: Path) -> dict[str, dict]:
    return {pin["identity"]: pin["state"] for pin in json.loads(path.read_text())["pins"]}


def commands(path: Path) -> list[str]:
    """Shell commands with their continuation lines joined."""
    return re.sub(r"\\\n\s*", " ", path.read_text()).splitlines()


class PackagePins(unittest.TestCase):
    def test_the_app_pins_are_tracked_in_git(self):
        self.assertTrue(RESOLVED.exists(), "the generated project's Package.resolved is part of the repository")
        ignored = subprocess.run(["git", "check-ignore", "-q", str(RESOLVED)], cwd=APP)
        self.assertEqual(ignored.returncode, 1, ".gitignore must not ignore the app's Package.resolved")
        self.assertIn("grdb.swift", pins(RESOLVED))

    def test_the_package_builds_pin_the_same_versions_as_the_app(self):
        app = pins(RESOLVED)
        for package in ("SuiteKit", "MongoKit", "BisonKit"):
            for identity, state in pins(APP / "Packages" / package / "Package.resolved").items():
                self.assertEqual(state, app.get(identity), f"{package} pins {identity} differently from the app")

    def test_no_purchase_package_is_pinned(self):
        """FREE-01: nothing in the app is for sale."""
        for path in [RESOLVED] + [APP / "Packages" / package / RESOLVED.name
                                  for package in ("SuiteKit", "MongoKit", "BisonKit")]:
            bought = [identity for identity in pins(path) if re.search(r"purchase|revenuecat|storekit", identity)]
            self.assertEqual(bought, [], str(path.relative_to(APP)))

    def test_every_build_uses_only_the_pinned_versions(self):
        sources = [SCRIPTS / "release.sh", APP.parent / "Makefile"]
        builds = [(path.name, command) for path in sources for command in commands(path)
                  if re.search(r"\bxcodebuild\b.*\b(archive|build|test)\b", command) and "-exportArchive" not in command]
        self.assertGreaterEqual(len(builds), 3)
        for name, command in builds:
            self.assertRegex(command, r"-onlyUsePackageVersionsFromResolvedFile|\$\(PINNED\)", f"{name}: {command}")

    def test_the_acknowledgements_list_the_pinned_version(self):
        self.assertEqual(acknowledgements.RESOLVED, RESOLVED)
        self.assertEqual(acknowledgements.pinned_version("GRDB.swift"), pins(RESOLVED)["grdb.swift"]["version"])
        with tempfile.TemporaryDirectory() as directory:
            resolved = Path(directory) / "Package.resolved"
            resolved.write_text(json.dumps({"pins": [{
                "identity": "grdb.swift", "kind": "remoteSourceControl",
                "location": "https://github.com/groue/GRDB.swift.git", "state": {"version": "9.9.9"},
            }], "version": 3}))
            self.assertEqual(acknowledgements.pinned_version("GRDB.swift", resolved), "9.9.9")
            with self.assertRaises(SystemExit):
                acknowledgements.pinned_version("Missing.swift", resolved)


if __name__ == "__main__":
    unittest.main()
