"""scripts/ci-signing.sh: the certificate, its profile, the notarization key and the team on a GitHub Mac, put there for
one run and taken away after it (AC16).

In the repository the script would write and delete app/config/Team.local.xcconfig, the real team's file, which Git
can't bring back. So only a copy in a temporary folder ever runs here, with a home, a runner's folder and a made-up
`security` of its own, and Checkout.execute refuses anything else.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import base64
import os
import plistlib
import re
import shlex
import signal
import unittest
from pathlib import Path
from unittest import mock

from test_github_draft import IMPORT, REMOVE, WORKFLOW, place, read_yaml, steps
from test_release import OTHER_TEAM, REPO, SCRIPTS, TEAM, Checkout, Run, stub

UUID = "0A1B2C3D-0000-1111-2222-333344445555"
CERTIFICATE = b"an invented certificate and its key \x00\x01\xfe\xff"
NOTARY_KEY = b"an invented key for the notary service\n"


def profile(app_id: str) -> bytes:
    return plistlib.dumps({"UUID": UUID, "Name": "An invented profile", "TeamIdentifier": [TEAM],
                           "Entitlements": {"com.apple.application-identifier": app_id}})


PROFILE = profile(f"{TEAM}.app.tallhorn")


def as_secret(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


SECRETS = {
    "DEVELOPER_ID_P12_BASE64": as_secret(CERTIFICATE),
    # With what a shell could trip over.
    "DEVELOPER_ID_P12_PASSWORD": "in vented \"$HOME\" `id` '*' \\",
    "DEVELOPER_ID_PROFILE_BASE64": as_secret(PROFILE),
    "ASC_KEY_P8_BASE64": as_secret(NOTARY_KEY),
    "APPLE_TEAM_ID": TEAM,
}


class GitHubMac(Checkout):
    """A made-up GitHub Mac: a home with a keychain and a profile that were there before, the runner's folder, the file
    that hands settings to later steps, and a `security` that keeps its list of keychains in a file."""

    source = SCRIPTS / "ci-signing.sh"
    settings = ("config/Release.xcconfig",)
    real_tools = ("base64", "bash", "cat", "dirname", "grep", "mkdir", "mv", "openssl", "plutil", "rm", "sed")
    stand_ins = ("codesign", "curl", "gh", "git", "open", "security", "xcodebuild", "xcrun")

    def __init__(self, test: unittest.TestCase):
        super().__init__(test)
        self.home = self.root / "home"
        self.temp = self.root / "runner temp"
        self.handed_on = self.root / "github.env"
        self.search_list = self.root / "search-list"
        self.profiles = self.home / "Library/Developer/Xcode/UserData/Provisioning Profiles"
        login = self.home / "Library/Keychains/login.keychain-db"
        self.others = [str(login), str(self.home / "Library/Keychains/some one's.keychain-db")]
        for folder in (self.temp, self.profiles, login.parent):
            folder.mkdir(parents=True)
        login.write_text("another keychain")
        (self.profiles / "11111111-2222-3333-4444-555555555555.provisionprofile").write_text("another profile")
        self.handed_on.write_text("EARLIER=kept\n")
        self.list_keychains(*self.others)
        self.answer_as_security()

    def list_keychains(self, *paths: str) -> None:
        self.search_list.write_text("".join(f'    "{path}"\n' for path in paths))

    def listed(self) -> list:
        return re.findall(r'"(.*)"', self.search_list.read_text())

    def answer_as_security(self, fails="nothing") -> None:
        """`fails`: the words of the command that doesn't work. It talks more than the real one: what it says and the
        script lets through is in GitHub's public log."""
        listed, certificate = (shlex.quote(str(path)) for path in (self.search_list, self.records / "certificate"))
        self.stand_in("security", f"""\
for last; do :; done
case " $* " in *" {fails} "*) echo "security: it didn't work" >&2; exit 1 ;; esac
case "$1" in
  create-keychain) echo "$@"; echo "a made-up keychain" > "$last" ;;
  set-keychain-settings | unlock-keychain) echo "$@"; [ -f "$last" ] || exit 44 ;;
  import) /bin/cp -p "$2" {certificate}; echo "imported: $*" ;;
  set-key-partition-list) echo 'labl="Developer ID Application: Someone ({TEAM})"'; echo "$*" >&2 ;;
  cms) [ "$2 $3" = "-D -i" ] || unexpected "$@"; /bin/cat "$4" ;;
  list-keychains)
    [ "$2 $3" = "-d user" ] || unexpected "$@"
    if [ "$4" = -s ]; then shift 4; for path; do printf '    "%s"\\n' "$path"; done > {listed}
    else /bin/cat {listed}; fi ;;
  delete-keychain)
    /bin/rm "$2"
    /usr/bin/grep -vF "\\"$2\\"" {listed} > {listed}.new
    /bin/mv {listed}.new {listed} ;;
  *) unexpected "$@" ;;
esac""")

    def run(self, *args: str, given=None) -> Run:
        """`given`: what differs in the environment; None leaves a variable out."""
        env = {**self.environment(), "HOME": str(self.home), "GITHUB_ACTIONS": "true", "RUNNER_TEMP": str(self.temp),
               "GITHUB_ENV": str(self.handed_on), **(given or {})}
        return self.execute(args, {name: value for name, value in env.items() if value is not None})

    def bring_in(self, **changed) -> Run:
        return self.run("import", given={**SECRETS, **changed})

    def files(self) -> dict:
        """Everything the script may change: the files of the home, the runner's folder and the project's settings."""
        found = {path: path.read_bytes() for folder in (self.home, self.temp, self.app / "config")
                 for path in folder.rglob("*") if path.is_file()}
        return {**found, self.search_list: self.search_list.read_bytes()}


class OnlyOnGitHub(unittest.TestCase):
    def test_nothing_outside_the_temporary_folder_is_run_or_worked_on(self):
        # No file has this name, so that nothing is lost should the refusal ever not work.
        inside = SCRIPTS / "no-such-script.sh"
        mac = GitHubMac(self)
        link = mac.app / "scripts/link.sh"
        link.symlink_to(inside)
        for script in (inside, link):
            mac.script = script
            with self.subTest(script=script), self.assertRaisesRegex(AssertionError, "not in the temporary folder"):
                mac.run("remove")
        mac = GitHubMac(self)
        for name in ("HOME", "RUNNER_TEMP", "GITHUB_ENV"):
            with self.subTest(name=name), self.assertRaisesRegex(AssertionError, "not in the temporary folder"):
                mac.run("remove", given={name: str(REPO / "no-such-folder")})

    def test_anywhere_else_it_refuses_and_changes_nothing(self):
        """On the maintainer's Mac it would lose them their team's file and the order of their keychains."""
        mac = GitHubMac(self)
        mac.local_team_file.write_text(f"DEVELOPMENT_TEAM = {OTHER_TEAM}\n")
        self.assertEqual(mac.run("import", given=SECRETS).returncode, 0)
        mac.local_team_file.write_text(f"DEVELOPMENT_TEAM = {OTHER_TEAM}\n")
        before = {**mac.files(), "handed on": mac.handed_on.read_bytes()}
        # These tests may run on GitHub themselves, where the variable is set.
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "RUNNER_TEMP": str(mac.temp)}):
            for mode in ("import", "remove"):
                for elsewhere in (*({"GITHUB_ACTIONS": value} for value in (None, "", "false", "1", "true ")),
                                  {"RUNNER_TEMP": None}, {"RUNNER_TEMP": ""}):
                    with self.subTest(mode=mode, elsewhere=elsewhere):
                        result = mac.run(mode, given={**SECRETS, **elsewhere})
                        self.assertEqual((result.returncode, result.stdout, result.calls), (1, "", []))
                        self.assertRegex(result.stderr, r"\A.*GitHub Actions.*\n\Z")
                        self.assertEqual({**mac.files(), "handed on": mac.handed_on.read_bytes()}, before)

    def test_wrong_arguments_are_refused(self):
        mac = GitHubMac(self)
        before = mac.files()
        for args in ((), ("",), ("both",), ("Import",), ("--import",), ("import", "remove"), ("remove", "x")):
            with self.subTest(args=args):
                result = mac.run(*args, given=SECRETS)
                self.assertEqual((result.returncode, result.stdout, result.calls), (64, "", []))
                self.assertRegex(result.stderr, r"\Ausage: scripts/ci-signing\.sh import \| remove\n\Z")
                self.assertEqual(mac.files(), before)


def after(call: list, word: str) -> str:
    return call[call.index(word) + 1]


class Import(unittest.TestCase):
    def brought_in(self, **changed):
        mac = GitHubMac(self)
        result = mac.bring_in(**changed)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        return mac, result

    def test_the_certificate_goes_to_a_keychain_of_its_own(self):
        mac, result = self.brought_in()
        (made,) = result.of("security", "create-keychain")
        keychain = made[-1]
        self.assertTrue(Path(keychain).is_relative_to(mac.temp))
        self.assertTrue(Path(keychain).is_file())
        (imported,) = result.of("security", "import")
        self.assertEqual(after(imported, "-k"), keychain)
        self.assertEqual(after(imported, "-P"), SECRETS["DEVELOPER_ID_P12_PASSWORD"])
        self.assertEqual((mac.records / "certificate").read_bytes(), CERTIFICATE)
        # It's open, and codesign may use the key without a window that asks.
        (opened,) = result.of("security", "unlock-keychain")
        (allowed,) = result.of("security", "set-key-partition-list")
        self.assertEqual((opened[-1], allowed[-1]), (keychain, keychain))
        self.assertIn("apple:", after(allowed, "-S").split(","))
        self.assertEqual({after(made, "-p"), after(opened, "-p"), after(allowed, "-k")}, {after(made, "-p")})

    def test_only_codesign_and_security_may_use_the_key_in_it(self):
        _, result = self.brought_in()
        (imported,) = result.of("security", "import")
        allowed = [path for word, path in zip(imported, imported[1:]) if word == "-T"]
        self.assertEqual(sorted(allowed), ["/usr/bin/codesign", "/usr/bin/security"])
        self.assertNotIn("-A", imported)

    def test_the_keychains_password_is_random_and_masked_before_anything_prints_it(self):
        passwords = []
        for _ in range(2):
            _, result = self.brought_in()
            password = after(result.of("security", "create-keychain")[0], "-p")
            passwords.append(password)
            self.assertRegex(password, r"\A[0-9A-Za-z+/=]{32,}\Z")
            # The first line with it is the one that tells GitHub to hide it from then on.
            first = next(line for line in result.stdout.splitlines() if password in line)
            self.assertEqual(first, f"::add-mask::{password}")
            self.assertNotIn(password, result.stderr)
        self.assertNotEqual(*passwords)

    def test_the_macs_other_keychains_stay_in_the_search_list(self):
        for others in (None, [], ["/Library/Keychains/System.keychain"]):
            with self.subTest(others=others):
                mac = GitHubMac(self)
                if others is not None:
                    mac.others = others
                    mac.list_keychains(*others)
                result = mac.bring_in()
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                keychain = result.of("security", "create-keychain")[0][-1]
                self.assertEqual(mac.listed(), [keychain, *mac.others])

    def test_the_keychain_stays_open_for_as_long_as_the_job_may_run(self):
        _, result = self.brought_in()
        (settings,) = result.of("security", "set-keychain-settings")
        (job,) = read_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"].values()
        self.assertGreaterEqual(int(settings[-2]), job["timeout-minutes"] * 60)

    def test_the_profile_lands_under_its_uuid_where_xcode_looks(self):
        mac, _ = self.brought_in()
        self.assertEqual((mac.profiles / f"{UUID}.provisionprofile").read_bytes(), PROFILE)
        self.assertEqual(len(list(mac.profiles.iterdir())), 2)  # with the one that was there

    def test_later_steps_get_the_profiles_name_and_the_keys_place_and_no_secret(self):
        mac, _ = self.brought_in()
        earlier, *new = mac.handed_on.read_text().splitlines()
        self.assertEqual(earlier, "EARLIER=kept")
        handed_on = dict(line.split("=", 1) for line in new)
        self.assertEqual(sorted(handed_on), ["ASC_KEY_PATH", "DIRECT_PROFILE_SPECIFIER"])
        self.assertEqual(handed_on["DIRECT_PROFILE_SPECIFIER"], UUID)
        key = Path(handed_on["ASC_KEY_PATH"])
        self.assertTrue(key.is_absolute() and key.is_relative_to(mac.temp))
        self.assertEqual(key.read_bytes(), NOTARY_KEY)

    def test_the_team_file_holds_the_team_and_nothing_else(self):
        mac, _ = self.brought_in()
        self.assertEqual(mac.local_team_file.read_text(), f"DEVELOPMENT_TEAM = {TEAM}\n")

    def test_only_the_owner_can_read_what_it_writes(self):
        self.addCleanup(os.umask, os.umask(0o022))  # As most Macs have it, whatever this one does.
        mac = GitHubMac(self)
        there = set(mac.files())
        self.assertEqual(mac.bring_in().returncode, 0)
        # The certificate as well, in the moment it's imported.
        written = [path for path in mac.files() if path not in there] + [mac.records / "certificate"]
        self.assertGreaterEqual(len(written), 5)
        for path in written:
            with self.subTest(file=path.name):
                self.assertEqual(path.stat().st_mode & 0o077, 0)

    def test_a_secret_pasted_in_lines_is_read_too(self):
        """As `base64` writes it on other systems."""
        in_lines = {name: "\n".join(re.findall(".{1,64}", value)) + "\n" for name, value in SECRETS.items()
                    if name.endswith("_BASE64")}
        self.assertGreater(in_lines["DEVELOPER_ID_PROFILE_BASE64"].count("\n"), 3)
        mac, _ = self.brought_in(**in_lines)
        self.assertEqual((mac.records / "certificate").read_bytes(), CERTIFICATE)
        self.assertEqual((mac.profiles / f"{UUID}.provisionprofile").read_bytes(), PROFILE)

    def assert_tells_nothing(self, result: Run) -> None:
        """GitHub hides a secret's own text in the log, but not what it holds, nor a part of it."""
        said = result.stdout + result.stderr
        for secret in (*SECRETS.values(), CERTIFICATE[:20].decode(), NOTARY_KEY.decode().strip(), "Someone"):
            self.assertNotIn(secret, said)

    def test_nothing_it_was_given_is_in_its_output(self):
        _, result = self.brought_in()
        self.assert_tells_nothing(result)

    def assert_stops(self, mac: GitHubMac, result: Run) -> None:
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("✓", result.stdout)
        self.assert_tells_nothing(result)
        # What it didn't finish, no later step is told of.
        self.assertEqual(mac.handed_on.read_text(), "EARLIER=kept\n")
        self.assertFalse(mac.local_team_file.exists())

    def test_a_missing_secret_is_named_before_anything_is_changed(self):
        mac = GitHubMac(self)
        before = mac.files()
        for name in SECRETS:
            for value in (None, ""):  # GitHub gives an empty text for a secret nobody set.
                with self.subTest(secret=name, value=value):
                    result = mac.bring_in(**{name: value})
                    self.assert_stops(mac, result)
                    self.assertRegex(result.stderr, rf"\A.*\b{name}\b.*\n\Z")
                    self.assertEqual((result.stdout, result.calls, mac.files()), ("", [], before))

    def test_a_broken_secret_is_named(self):
        for name, broken in {
            "DEVELOPER_ID_P12_BASE64": ["a file's name!", "%", "===="],
            "DEVELOPER_ID_PROFILE_BASE64": ["a file's name!", as_secret(b"no profile"),
                                            as_secret(plistlib.dumps({"Name": "without a UUID"})),
                                            as_secret(plistlib.dumps({"UUID": "../../../../config/somewhere-else-x"})),
                                            as_secret(plistlib.dumps({"UUID": UUID + "0"}))],
            "ASC_KEY_P8_BASE64": ["a file's name!", "%", "===="],
            "APPLE_TEAM_ID": [TEAM[:9], TEAM + "0", TEAM.lower(), "INVENTÉD00", "INVENT ED0", f"Someone ({TEAM})"],
        }.items():
            for value in broken:
                with self.subTest(secret=name, value=value):
                    mac = GitHubMac(self)
                    result = mac.bring_in(**{name: value})
                    self.assert_stops(mac, result)
                    self.assertRegex(result.stderr, rf"\A.*\b{name}\b.*\n\Z")
                    self.assertNotIn(value, result.stdout + result.stderr)

    def test_a_profile_for_another_app_or_team_is_refused(self):
        for value in (profile(f"{TEAM}.app.other"), profile(f"{TEAM}.*"), profile(f"{OTHER_TEAM}.app.tallhorn"),
                      profile("app.tallhorn"), plistlib.dumps({"UUID": UUID})):
            with self.subTest(value=value):
                mac = GitHubMac(self)
                there = sorted(mac.profiles.iterdir())
                result = mac.bring_in(DEVELOPER_ID_PROFILE_BASE64=as_secret(value))
                self.assert_stops(mac, result)
                self.assertEqual(result.stderr, "DEVELOPER_ID_PROFILE_BASE64 is a profile for another app or team, "
                                                "not for app.tallhorn\n")
                self.assertEqual(sorted(mac.profiles.iterdir()), there)

    def test_a_value_of_several_lines_is_refused_though_one_line_would_do(self):
        """The others would be lines of their own in the team's file, or in the settings of the steps after this one."""
        mac = GitHubMac(self)
        before = mac.files()
        for team in (f"{TEAM}\nCODE_SIGN_STYLE = Manual", f"x\n{TEAM}"):
            with self.subTest(team=team):
                result = mac.bring_in(APPLE_TEAM_ID=team)
                self.assert_stops(mac, result)
                self.assertEqual(result.stderr, "APPLE_TEAM_ID isn't ten capital letters and digits\n")
                self.assertEqual((result.calls, mac.files()), ([], before))
        there = sorted(mac.profiles.iterdir())
        uuid = f"{UUID}\nPATH=/somewhere"
        result = mac.bring_in(DEVELOPER_ID_PROFILE_BASE64=as_secret(plistlib.dumps({"UUID": uuid})))
        self.assert_stops(mac, result)
        self.assertEqual(result.stderr, "DEVELOPER_ID_PROFILE_BASE64 isn't a provisioning profile\n")
        self.assertEqual(sorted(mac.profiles.iterdir()), there)

    def test_a_team_pasted_with_a_line_break_at_its_end_is_taken_without_it(self):
        mac = GitHubMac(self)
        result = mac.bring_in(APPLE_TEAM_ID=f"{TEAM}\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(mac.local_team_file.read_text(), f"DEVELOPMENT_TEAM = {TEAM}\n")

    def test_a_certificate_that_doesnt_open_or_has_no_key_is_named(self):
        for fails, names in {"import": ("certificate", "password"),
                             "set-key-partition-list": ("certificate", "private key")}.items():
            with self.subTest(fails=fails):
                mac = GitHubMac(self)
                mac.answer_as_security(fails=fails)
                result = mac.bring_in()
                self.assert_stops(mac, result)
                for name in names:
                    self.assertIn(name, result.stderr.splitlines()[-1])

    def test_the_workflow_hands_it_exactly_the_secrets_it_reads(self):
        workflow = read_yaml(WORKFLOW.read_text(encoding="utf-8"))
        self.assertEqual(steps(workflow)[place(workflow, IMPORT)]["env"],
                         {name: f"${{{{ secrets.{name} }}}}" for name in SECRETS})
        # And none to the clean-up, which the tests below run without them.
        self.assertNotIn("env", steps(workflow)[place(workflow, REMOVE)])


class Remove(unittest.TestCase):
    def assert_removes_all(self, mac: GitHubMac, before: dict) -> Run:
        result = mac.run("remove")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(mac.files(), before)
        return result

    def test_it_takes_away_all_that_import_brought(self):
        mac = GitHubMac(self)
        before = mac.files()
        self.assertEqual(mac.bring_in().returncode, 0)
        self.assertGreaterEqual(len(mac.files()), len(before) + 4)
        result = self.assert_removes_all(mac, before)
        # By security, so that the keychain is gone from its list too.
        self.assertEqual(len(result.of("security", "delete-keychain")), 1)
        self.assertEqual(mac.listed(), mac.others)

    def test_it_takes_away_what_an_import_that_stopped_halfway_left(self):
        for fails in ("create-keychain", "set-keychain-settings", "unlock-keychain", "import", "set-key-partition-list",
                      "list-keychains -d user -s", "cms"):
            with self.subTest(stopped_at=fails):
                mac = GitHubMac(self)
                before = mac.files()
                mac.answer_as_security(fails=fails)
                self.assertNotEqual(mac.bring_in().returncode, 0)
                self.assertNotEqual(mac.files(), before)
                mac.answer_as_security()
                self.assert_removes_all(mac, before)
        for name in ("DEVELOPER_ID_PROFILE_BASE64", "ASC_KEY_P8_BASE64"):
            with self.subTest(broken=name):
                mac = GitHubMac(self)
                before = mac.files()
                self.assertNotEqual(mac.bring_in(**{name: "a file's name!"}).returncode, 0)
                self.assertNotEqual(mac.files(), before)
                self.assert_removes_all(mac, before)

    def test_it_takes_away_the_profile_of_a_run_cancelled_the_moment_it_was_there(self):
        mac = GitHubMac(self)
        before = mac.files()
        (mac.tools / "mv").unlink()
        stub(mac.tools, "mv", '/bin/mv "$@"; kill -9 $PPID')
        self.assertEqual(mac.bring_in().returncode, -signal.SIGKILL)
        self.assertTrue((mac.profiles / f"{UUID}.provisionprofile").exists())
        self.assert_removes_all(mac, before)

    def test_with_nothing_there_it_does_nothing_and_succeeds(self):
        mac = GitHubMac(self)
        before = mac.files()
        for _ in range(2):
            self.assertEqual(self.assert_removes_all(mac, before).calls, [])

    def test_a_keychain_that_wont_go_keeps_nothing_else_there(self):
        mac = GitHubMac(self)
        before = mac.files()
        self.assertEqual(mac.bring_in().returncode, 0)
        mac.answer_as_security(fails="delete-keychain")
        self.assertEqual(mac.run("remove").returncode, 0)
        left = {path: data for path, data in mac.files().items() if path != mac.search_list}
        self.assertEqual(left, {path: data for path, data in before.items() if path != mac.search_list})


if __name__ == "__main__":
    unittest.main()
