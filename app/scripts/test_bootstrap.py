"""scripts/bootstrap.sh: where a fresh clone gets its tools from. On GitHub (--ci) nothing is from Homebrew, whose
packages aren't pinned: the same Mac later holds the signing certificate (AC16).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import hashlib
import io
import os
import re
import shlex
import shutil
import unittest
import zipfile
from pathlib import Path

from test_release import SCRIPTS, Checkout, Run, stub

# What Homebrew gives a developer's Mac.
FROM_HOMEBREW = ("xcodegen", "xcbeautify", "pkg-config", "cmake", "node", "gitleaks")


class FreshClone(Checkout):
    """A clone in which nothing is built yet, on a Mac with every tool. `curl` gives out a made-up XcodeGen, and the
    script's copy knows that one's checksum. Nothing has an answer for an installer, so a call to one fails the test."""

    source = SCRIPTS / "bootstrap.sh"
    settings = ("project.yml",)
    real_tools = ("bash", "cat", "dirname", "ditto", "mkdir", "rm", "shasum")
    stand_ins = (*FROM_HOMEBREW, "brew", "curl", "gem", "git", "npm", "npx", "pip3", "sudo", "xcrun")
    looked_at = 'export PATH="$tools/xcodegen/bin:$PATH"'  # One folder more, in this checkout.

    def __init__(self, test: unittest.TestCase):
        super().__init__(test)
        self.later_path = self.root / "github.path"
        self.later_path.write_text("/earlier\n")
        self.unpacked = self.app / "build/tools/xcodegen"
        self.stand_in("git", '[ "$*" = "config core.hooksPath .githooks" ] || unexpected "$@"')
        self.stand_in("xcrun", '[ "$*" = "swift-format --version" ] || unexpected "$@"')
        self.stand_in("xcodegen", '[ "$1" = generate ] || unexpected "$@"')
        for name, libraries in (("build-cmongo.sh", "CMongo COpenSSL"), ("build-cssh2.sh", "CSSH2")):
            self.stand_in(name, f"for name in {libraries}; do /bin/mkdir -p Vendor/$name.xcframework; done")
            stub(self.app / "scripts", name, f". {shlex.quote(str(self.answers / name))}")
        self.stand_in("downloaded", "")
        self.download = self.made_up_xcodegen()
        self.give_out(self.download)
        self.expect(self.download)

    def made_up_xcodegen(self, also="") -> bytes:
        """A zip laid out like the real one, whose program writes down its calls under the name "downloaded"."""
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            program = zipfile.ZipInfo("xcodegen/bin/xcodegen")
            program.external_attr = 0o100755 << 16
            archive.writestr(program, f"#!/bin/sh\n. {shlex.quote(str(self.answers / 'downloaded'))}\n{also}")
            archive.writestr("xcodegen/share/xcodegen/SettingPresets/base.yml", "a: b\n")
        return data.getvalue()

    def give_out(self, data: bytes) -> None:
        file = self.records / "download"
        file.write_bytes(data)
        self.stand_in("curl", f"""\
for word; do
  case "$previous" in -o | --output) to="$word" ;; esac
  previous="$word"
done
/bin/cp {shlex.quote(str(file))} "$to\"""")

    def set(self, name: str, value: str) -> None:
        """Another value for one of the script's own settings, in the copy."""
        text, changed = re.subn(rf"^{name}=.*$", f"{name}={value}", self.script.read_text(), flags=re.MULTILINE)
        if changed != 1:
            raise AssertionError(f"the script sets {name} {changed} times")
        self.script.write_text(text)

    def expect(self, data: bytes) -> None:
        self.set("xcodegen_sha256", hashlib.sha256(data).hexdigest())

    def without(self, *tools: str) -> None:
        for name in tools:
            (self.tools / name).unlink()

    def run(self, *args: str, given=None) -> Run:
        env = {**self.environment(), "GITHUB_PATH": str(self.later_path), **(given or {})}
        return self.execute(args, {name: value for name, value in env.items() if value is not None})


def setting(name: str) -> str:
    (value,) = re.findall(rf"^{name}=(.*)$", FreshClone.source.read_text(encoding="utf-8"), re.MULTILINE)
    return value


class OnGitHub(unittest.TestCase):
    def test_the_whole_setup_takes_one_checked_download_and_nothing_from_an_installer(self):
        clone = FreshClone(self)
        result = clone.run("--ci")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual([call[0] for call in result.calls],
                         ["curl", "xcrun", "git", "build-cmongo.sh", "build-cssh2.sh", "downloaded"])
        # The downloaded XcodeGen makes the project, though the Mac has one of its own.
        self.assertEqual(result.calls[-1][1:], ["generate", "--spec", "project.yml"])

    def test_the_steps_after_it_find_the_downloaded_xcodegen_too(self):
        clone = FreshClone(self)
        self.assertEqual(clone.run("--ci").returncode, 0)
        earlier, folder = clone.later_path.read_text().splitlines()
        self.assertEqual(earlier, "/earlier")
        self.assertTrue(Path(folder).is_absolute())
        self.assertEqual(shutil.which("xcodegen", path=folder), str(clone.unpacked / "bin/xcodegen"))

    def test_it_works_where_no_later_step_is_to_be_told(self):
        result = FreshClone(self).run("--ci", given={"GITHUB_PATH": None})
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(len(result.of("downloaded")), 1)

    def test_xcodegen_comes_from_its_github_release_of_the_version_named(self):
        self.assertRegex(setting("xcodegen_version"), r"\A\d+\.\d+\.\d+\Z")
        for version in (setting("xcodegen_version"), "9.8.7"):
            with self.subTest(version=version):
                clone = FreshClone(self)
                clone.set("xcodegen_version", version)
                (asked,) = clone.run("--ci").of("curl")
                self.assertEqual([word for word in asked if "://" in word or word.startswith("github")], [
                    f"https://github.com/yonaskolb/XcodeGen/releases/download/{version}/xcodegen.zip"])

    def test_the_checksum_is_a_whole_sha_256(self):
        self.assertRegex(setting("xcodegen_sha256"), r"\A[0-9a-f]{64}\Z")

    def test_a_download_with_another_checksum_is_neither_unpacked_nor_run(self):
        sentence = f"the XcodeGen {setting('xcodegen_version')} download doesn't have the expected checksum\n"
        clone = FreshClone(self)
        for name, data in {"another program": clone.made_up_xcodegen(also="echo more\n"), "nothing": b""}.items():
            with self.subTest(download=name):
                clone.give_out(data)
                self.assert_stops_at_the_download(clone, sentence)

    def assert_stops_at_the_download(self, clone: FreshClone, sentence=None) -> None:
        result = clone.run("--ci")
        self.assertNotEqual(result.returncode, 0)
        if sentence:
            self.assertEqual((result.returncode, result.stdout, result.stderr), (1, "", sentence))
        self.assertEqual([call[0] for call in result.calls], ["curl"])
        self.assertFalse(clone.unpacked.exists())
        self.assertEqual(clone.later_path.read_text(), "/earlier\n")

    def test_a_download_that_fails_stops_it(self):
        clone = FreshClone(self)
        # One from an earlier run doesn't stand in for it.
        (clone.unpacked / "bin").mkdir(parents=True)
        clone.stand_in("curl", 'echo "curl: (22) The requested URL returned error: 404" >&2; exit 22')
        self.assert_stops_at_the_download(clone)

    def test_without_a_tool_of_the_image_it_stops_and_installs_nothing(self):
        for tool in ("cmake", "pkg-config"):
            with self.subTest(missing=tool):
                clone = FreshClone(self)
                clone.without(tool)
                result = clone.run("--ci")
                self.assertEqual((result.returncode, result.stdout, result.calls), (1, "", []))
                self.assertRegex(result.stderr, rf"\A.*\b{tool}\b.*\n\Z")

    def test_it_needs_none_of_the_tools_only_a_developer_uses(self):
        clone = FreshClone(self)
        clone.without("xcodegen", "xcbeautify", "node", "gitleaks", "brew", "npm", "npx", "pip3", "gem")
        result = clone.run("--ci")
        self.assertEqual((result.returncode, result.stderr), (0, ""))

    def test_an_installer_called_in_passing_fails_these_tests(self):
        """Also where the script drops what it says and goes on."""
        for command in ("brew install cmake", "pip3 install x"):
            with self.subTest(command=command):
                clone = FreshClone(self)
                clone.script.write_text(f"#!/bin/bash\n{command} >/dev/null 2>&1 || true\n")
                with self.assertRaisesRegex(AssertionError, f"no answer for: {command}"):
                    clone.run("--ci")


class OnADevelopersMac(unittest.TestCase):
    def clone(self) -> FreshClone:
        clone = FreshClone(self)
        # As Homebrew does, it puts the program where the next command finds it.
        clone.stand_in("brew", f"""\
[ "$1" = install ] && [ $# = 2 ] || unexpected "$@"
/bin/ln -s {shlex.quote(str(clone.root / "stand-in"))} {shlex.quote(str(clone.tools))}/"$2\"""")
        clone.stand_in("curl", 'unexpected "$@"')
        return clone

    def test_homebrew_installs_what_is_missing_and_nothing_else(self):
        for missing in ((), FROM_HOMEBREW):
            with self.subTest(missing=missing):
                clone = self.clone()
                clone.without(*missing)
                result = clone.run()
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertEqual(sorted(call[1:] for call in result.of("brew")),
                                 sorted(["install", tool] for tool in missing))
                # The Mac's own XcodeGen makes the project, and nothing is downloaded or told to later steps.
                self.assertEqual(result.calls[-1], ["xcodegen", "generate", "--spec", "project.yml"])
                self.assertFalse(clone.unpacked.exists())
                self.assertEqual(clone.later_path.read_text(), "/earlier\n")

    def test_without_homebrew_it_says_where_to_get_it(self):
        clone = self.clone()
        clone.without("brew", "cmake")
        result = clone.run()
        self.assertEqual((result.returncode, result.calls), (1, []))
        self.assertIn("https://brew.sh", result.stdout + result.stderr)

    def test_only_the_c_libraries_that_are_missing_are_built(self):
        for there, built in {("CMongo", "CSSH2"): ["build-cmongo.sh"],
                             ("CMongo", "COpenSSL"): ["build-cssh2.sh"]}.items():
            with self.subTest(there=there):
                clone = self.clone()
                for name in there:
                    os.makedirs(clone.app / f"Vendor/{name}.xcframework")
                result = clone.run()
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertEqual([call[0] for call in result.calls if call[0].startswith("build-")], built)


class Arguments(unittest.TestCase):
    def test_wrong_arguments_are_refused(self):
        clone = FreshClone(self)
        for args in (("ci",), ("--ci", "more")):
            with self.subTest(args=args):
                result = clone.run(*args)
                self.assertEqual((result.returncode, result.stdout, result.calls), (64, "", []))
                self.assertEqual(result.stderr, "usage: scripts/bootstrap.sh [--ci]\n")


if __name__ == "__main__":
    unittest.main()
