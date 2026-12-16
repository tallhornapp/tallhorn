"""scripts/release.sh: its modes, what it needs before it builds, the signing team, the address for newer versions
and latest.json, and the download's whole build with stand-ins for Xcode's and Apple's tools, also with what GitHub's
Mac is given: a key for Apple's notary service and a profile to sign with.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import itertools
import json
import plistlib
import re
import shlex
import shutil
import stat
import subprocess
import tempfile
import unittest
from dataclasses import dataclass
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
APP = SCRIPTS.parent
RELEASE = SCRIPTS / "release.sh"
REPO = APP.parent

# Both invented: no tracked file may name the team that signs (AC16), and no test needs to know it.
TEAM = "INVENTED00"
OTHER_TEAM = "ANOTHER000"

# Where the download asks for the newest version (UPD-01), and the script's sentences.
LATEST = "https://tallhorn.app/latest.json"
NO_TEAM = "no signing team: put DEVELOPMENT_TEAM = <your team ID> in app/config/Team.local.xcconfig"
NO_ADDRESS = f"the download must have the update address {LATEST}"

# What a run finds on its PATH. Real are only tools that read and write the files they're given. Those that build,
# sign, judge, open the keychain or reach the network are stand-ins, and any other tool isn't found.
REAL_TOOLS = ("basename", "bash", "cat", "cp", "date", "dirname", "ditto", "find", "grep", "head", "ln", "mkdir",
              "plutil", "rm", "sed", "tail")
STAND_INS = ("codesign", "curl", "gh", "git", "hdiutil", "open", "otool", "security", "sleep", "spctl", "xcodebuild",
             "xcodegen", "xcrun")


def stub(directory: Path, name: str, body: str) -> None:
    path = directory / name
    path.write_text("#!/bin/sh\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


def ways_around_the_stand_ins(script: str) -> list:
    """The tools a script would run by their whole path, or by a PATH of its own, wherever the stand-ins are."""
    code = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
    # After -T, a path only names who may use a key (security import).
    paths = re.findall(
        r"(?<!-T )(?<![\w.}/])(/(?:usr|bin|sbin|opt|Library|System|Applications/\w)[^\s\"'`;)|]*)", code)
    # PlistBuddy has no other name, and only edits the file it's given.
    return [path for path in paths if path != "/usr/libexec/PlistBuddy"] + re.findall(
        r"\bPATH=|\bcommand\s+-p\b|\benv\s+-i\b", code)


def bundle(folder: Path, *, address=LATEST, version="1.3.0", minimum="15.0", binary=b"", binary_plist=False) -> Path:
    """A made-up app: an Info.plist and a "binary" of a few bytes. None leaves a key out."""
    contents = folder / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    keys = {"CFBundleName": "Tallhorn", "CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimum,
            "TallhornLatestVersionURL": address}
    (contents / "Info.plist").write_bytes(plistlib.dumps(
        {key: value for key, value in keys.items() if value is not None},
        fmt=plistlib.FMT_BINARY if binary_plist else plistlib.FMT_XML))
    (contents / "Resources/PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps({"NSPrivacyTracking": False}))
    (contents / "MacOS/Tallhorn").write_bytes(b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01\x00\xff\xfe" + binary)
    return folder


@dataclass
class Run:
    returncode: int
    stdout: str
    stderr: str
    calls: list  # What the stand-ins were called with, in order: [name, argument, …]

    def of(self, name: str, *words: str) -> list:
        return [call for call in self.calls if call[0] == name and all(word in call for word in words)]


class Checkout:
    """A made-up checkout in a temporary folder: the script, byte for byte, and the settings files it reads.

    The script works in the checkout it lies in and clears that one's build folder, so a run in here never touches a
    real build in app/build, and it finds no team but the one a test gives it. The release's other scripts are tested in
    checkouts of their own kind, which say what differs.
    """

    source = RELEASE
    settings = ("project.yml", "config/ExportOptions-DeveloperID.plist", "config/Release.xcconfig")
    real_tools = REAL_TOOLS
    stand_ins = STAND_INS

    # A line of the script that sets a PATH of its own and still finds the stand-ins.
    looked_at = ""

    def __init__(self, test: unittest.TestCase):
        around = ways_around_the_stand_ins("\n".join(
            line for line in self.source.read_text(encoding="utf-8").splitlines() if line.strip() != self.looked_at))
        if around:
            raise AssertionError(f"the script would run real tools, past the stand-ins: {around}")
        temporary = tempfile.TemporaryDirectory()
        test.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        if self.root.is_relative_to(REPO):
            raise AssertionError(f"the temporary folder is in the repository: {self.root}")
        self.app = self.root / "app"
        self.tools = self.root / "tools"
        self.answers = self.root / "answers"
        self.records = self.root / "records"
        for folder in (self.app / "scripts", self.app / "config", self.tools, self.answers, self.records):
            folder.mkdir(parents=True)
        self.script = Path(shutil.copy(self.source, self.app / "scripts"))
        for name in self.settings:
            shutil.copy(APP / name, self.app / name)
        self.local_team_file = self.app / "config/Team.local.xcconfig"
        self.team_file = self.root / "Team.xcconfig"
        self.team_file.write_text(f"DEVELOPMENT_TEAM = {TEAM}\n")

        for name in self.real_tools:
            (self.tools / name).symlink_to(shutil.which(name, path="/bin:/usr/bin"))
        # One program under every stand-in's name: macOS looks at each new one before it first runs, which takes time.
        stub(self.root, "stand-in", '. "${0%/*}/../answers/${0##*/}"')
        for name in self.stand_ins:
            (self.tools / name).symlink_to(self.root / "stand-in")
            self.stand_in(name, 'unexpected "$@"')

    def stand_in(self, name: str, body: str) -> None:
        """What a stand-in does once its arguments are written down. A call it has no answer for fails the test."""
        # In one write, since two of them may run at once, in a pipe.
        (self.answers / name).write_text(f"""\
printf '%s\\0' {name} "$@" "$(printf '\\001')" >> {shlex.quote(str(self.records / "calls"))}
unexpected() {{ echo {name} "$@" >> {shlex.quote(str(self.records / "unexpected"))}; exit 97; }}
{body}
""")

    def run(self, *args: str, team_config="", cwd=None, given=None) -> Run:
        """`team_config`: the file TEAM_CONFIG names, by default one with the invented team; None leaves it unset.
        `given`: what else is in the environment."""
        env = {**self.environment(), "NOTARY_PROFILE": "test-profile", **(given or {})}
        if team_config is not None:
            env["TEAM_CONFIG"] = str(team_config or self.team_file)
        return self.execute(args, env, cwd)

    def environment(self) -> dict:
        """All a run gets. It inherits nothing: the tests may run on GitHub, or beside somebody's keys."""
        return {"PATH": str(self.tools), "HOME": str(self.root), "TMPDIR": str(self.root), "LANG": "en_US.UTF-8"}

    def execute(self, args, env: dict, cwd=None) -> Run:
        """Runs the script, unless it or a folder it's sent to lies outside the temporary folder. In the repository it
        could delete the real team's file, which Git can't bring back."""
        places = ("HOME", "TMPDIR", "RUNNER_TEMP", "GITHUB_ENV", "GITHUB_PATH")
        for path in (self.script, cwd or self.app, *map(env.get, places)):
            if path and not Path(path).resolve().is_relative_to(self.root):
                raise AssertionError(f"not in the temporary folder: {path}")
        calls, unexpected = self.records / "calls", self.records / "unexpected"
        calls.write_bytes(b"")
        done = subprocess.run([str(self.script), *args], capture_output=True, encoding="utf-8", env=env,
                              cwd=cwd or self.app, timeout=60)
        if "command not found" in done.stderr:
            raise AssertionError(f"a tool without a stand-in: {done.stderr}")
        if unexpected.exists():
            raise AssertionError(f"a stand-in has no answer for: {unexpected.read_text()}")
        recorded = calls.read_bytes().decode("utf-8").split("\0\1\0")[:-1]
        return Run(done.returncode, done.stdout, done.stderr, [call.split("\0") for call in recorded])

    def exported_options(self) -> dict:
        return plistlib.loads((self.records / "options.plist").read_bytes())

    def equip(self, made: Path, *, stamps_address=True, image_failures=0, gatekeeper=None, gatekeeper_on=True,
              without_a_ticket="", apple_says="Accepted", uploads_lost=0, signed_with=None) -> None:
        """Stand-ins for a whole build. Xcode's archives the made-up app `made`, with the address it was given, as
        project.yml passes it on (`stamps_address=False` keeps the app's own), and exports what it archived.
        `without_a_ticket`: the file codesign finds no notarization for. `apple_says`: the answer to what it's sent.
        `uploads_lost`: how many times the connection drops before Apple has the first file.
        `signed_with`: entitlements the signed app has besides those it should."""
        verdicts = {"exec": "Notarized Developer ID", "open": "Notarized Developer ID", **(gatekeeper or {})}
        stamp = '/usr/bin/plutil -replace TallhornLatestVersionURL -string "$address" "$app/Contents/Info.plist"'
        if not stamps_address:
            stamp = ":"
        contents, environment, options, granted, images, uploads = (shlex.quote(str(path)) for path in (
            made / "Contents", self.records / "archive.env", self.records / "options.plist",
            self.records / "granted.plist", self.records / "images", self.records / "uploads"))
        # What the project asks for, and what signing makes of it: it fills in the team, and adds two names.
        asks = {"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True,
                "keychain-access-groups": ["$(AppIdentifierPrefix)app.tallhorn"]}
        (self.records / "asked.plist").write_bytes(plistlib.dumps(asks))
        (self.records / "granted.plist").write_bytes(plistlib.dumps({
            **asks, "keychain-access-groups": [f"{TEAM}.app.tallhorn"],
            "com.apple.application-identifier": f"{TEAM}.app.tallhorn", "com.apple.developer.team-identifier": TEAM,
            **(signed_with or {})}))
        # The real plutil, but for the project's list of entitlements: in here that's the made-up one, whatever file the
        # script takes for it. Which one it takes is in the calls.
        (self.tools / "plutil").unlink(missing_ok=True)
        (self.tools / "plutil").symlink_to(self.root / "stand-in")
        self.stand_in("plutil", f"""\
for file; do :; done
case "$file" in Apps/*) ;; *) exec /usr/bin/plutil "$@" ;; esac
left=$#
for word; do
  shift
  left=$((left - 1))
  [ "$left" -eq 0 ] || set -- "$@" "$word"
done
exec /usr/bin/plutil "$@" {shlex.quote(str(self.records / "asked.plist"))}""")
        self.stand_in("security", f"""\
[ "$1" = find-identity ] || unexpected "$@"
echo '  1) {"D" * 40} "Developer ID Application: Someone ({TEAM})"'""")
        self.stand_in("xcrun", f"""\
case "$2" in
  history | staple | validate) ;;
  submit)
    echo tried >> {uploads}
    [ "$(/usr/bin/grep -c tried {uploads})" -gt {uploads_lost} ] || {{ echo "Error: connectTimeout" >&2; exit 1; }}
    echo '{{"id":"made-up","status":"{apple_says}"}}' ;;
  log) echo "what Apple found" ;;
  *) unexpected "$@" ;;
esac""")
        self.stand_in("xcodegen", '[ "$1" = generate ] || unexpected "$@"')
        # Like the real one, it prints its command line.
        self.stand_in("xcodebuild", f"""\
echo "Command line invocation: xcodebuild $*"
for word; do
  case "$previous" in
    -archivePath) archive="$word" ;;
    -exportPath) export="$word" ;;
    -exportOptionsPlist) options="$word" ;;
  esac
  case "$word" in LATEST_VERSION_URL=*) address="${{word#*=}}" ;; esac
  previous="$word"
done
app="$archive/Products/Applications/Tallhorn.app"
case " $* " in
  *" archive "*)
    /usr/bin/env > {environment}
    /bin/mkdir -p "$app"
    /bin/cp -R {contents} "$app/Contents"
    {stamp} ;;
  *" -exportArchive "*)
    /bin/cp "$options" {options}
    /bin/mkdir -p "$export"
    /bin/cp -R "$app" "$export/Tallhorn.app"
    echo "a made-up profile" > "$export/Tallhorn.app/Contents/embedded.provisionprofile" ;;
  *) unexpected "$@" ;;
esac""")
        self.stand_in("codesign", f"""\
for file; do :; done
case " $* " in
  *" --check-notarization "*)
    [ "${{file##*/}}" != {shlex.quote(without_a_ticket)} ] || {{ echo "code failed to satisfy" >&2; exit 3; }} ;;
  *" --entitlements "*) /bin/cat {granted} ;;
  *" --verify "* | *" --sign "*) ;;
  *" -dvv "*)
    printf '%s\\n' "Authority=Developer ID Application: Someone" "flags=0x10000(runtime)" "Timestamp=now" >&2 ;;
  *) unexpected "$@" ;;
esac""")
        self.stand_in("otool", '[ "$1" = -l ] || unexpected "$@"')
        self.stand_in("hdiutil", f"""\
[ "$1" = create ] || unexpected "$@"
echo tried >> {images}
[ "$(/usr/bin/grep -c tried {images})" -gt {image_failures} ] || {{ echo "Resource busy" >&2; exit 1; }}
for image; do :; done
echo "a made-up disk image" > "$image"
""")
        self.stand_in("sleep", "")
        if not gatekeeper_on:
            # As on GitHub's Macs: it accepts anything, and doesn't say who notarized it. That it's off is in its words.
            self.stand_in("spctl", """\
case " $* " in
  *" --status "*) echo "assessments disabled" ;;
  *" -a "*) printf '%s\\n' "accepted" "override=security disabled" >&2 ;;
  *) unexpected "$@" ;;
esac""")
            return
        self.stand_in("spctl", f"""\
case " $* " in
  *" --status "*) echo "assessments enabled" ;;
  *" -t exec "*) echo "source={verdicts["exec"]}" >&2 ;;
  *" -t open "*) echo "source={verdicts["open"]}" >&2 ;;
  *) unexpected "$@" ;;
esac""")


class Release(unittest.TestCase):
    def run_release(self, *args: str, identities: str = "", notary_ok: bool = True) -> Run:
        """Runs the script in a made-up checkout, with `security` and `xcrun` stand-ins, up to the build."""
        checkout = Checkout(self)
        checkout.stand_in("security", f"/bin/cat <<'END'\n{identities}\nEND")
        checkout.stand_in("xcrun", "exit 0" if notary_ok else "exit 1")
        # Stops the run at the build.
        checkout.stand_in("xcodegen", "echo REACHED-BUILD >&2; exit 7")
        return checkout.run(*args)

    def test_unknown_modes_and_arguments_are_refused(self):
        for args in [(), ("zip",), ("dmg", "--upload"), ("mas",), ("mas", "--upload"), ("DMG",), ("check",), ("", "dmg")]:
            with self.subTest(args=args):
                result = self.run_release(*args)
                self.assertEqual(result.returncode, 64)
                # The usage line, with every mode the download needs.
                self.assertRegex(result.stderr, r"^usage: scripts/release\.sh (.* )?dmg ")
                self.assertIn("check-address <app> ", result.stderr)
                self.assertIn("write-latest <app> <file>", result.stderr)
                self.assertEqual((result.stdout, result.calls), ("", []))

    def test_dmg_without_a_developer_id_certificate_says_how_to_make_one(self):
        apple_distribution = f'  1) {"A" * 40} "Apple Distribution: Someone ({TEAM})"\n     1 valid identities found'
        result = self.run_release("dmg", identities=apple_distribution)
        self.assertEqual(result.returncode, 1)
        self.assertIn('No "Developer ID Application" certificate for your team', result.stderr)
        self.assertNotIn(TEAM, result.stderr)
        self.assertIn("Manage Certificates", result.stderr)
        self.assertNotIn("REACHED-BUILD", result.stderr)

    def test_another_teams_developer_id_certificate_doesnt_count(self):
        other = f'  1) {"B" * 40} "Developer ID Application: Someone Else ({OTHER_TEAM})"'
        result = self.run_release("dmg", identities=other)
        self.assertEqual(result.returncode, 1)
        self.assertIn("No \"Developer ID Application\" certificate", result.stderr)
        self.assertNotIn("REACHED-BUILD", result.stderr)

    def test_dmg_without_notarization_credentials_says_how_to_store_them(self):
        developer_id = f'  1) {"C" * 40} "Developer ID Application: Someone ({TEAM})"'
        result = self.run_release("dmg", identities=developer_id, notary_ok=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn('No working notarytool credentials named "test-profile"', result.stderr)
        self.assertNotIn(TEAM, result.stderr)
        self.assertIn("xcrun notarytool store-credentials test-profile --apple-id <your Apple ID> --team-id <your team ID>",
                      result.stderr)
        self.assertNotIn("REACHED-BUILD", result.stderr)

    def test_dmg_with_both_goes_on_to_build(self):
        developer_id = f'  1) {"D" * 40} "Developer ID Application: Someone ({TEAM})"'
        result = self.run_release("dmg", identities=developer_id)
        # It said "for your own Macs" before: superseded by AC15, anyone may download the image.
        self.assertIn("with Developer ID for download", result.stdout)
        self.assertIn("REACHED-BUILD", result.stderr)

    def test_the_downloads_entitlements_are_the_release_ones_plus_a_keychain_group(self):
        release = plistlib.loads((APP / "Apps/Bison/Bison.entitlements").read_bytes())
        direct = plistlib.loads((APP / "Apps/Bison/Bison-Direct.entitlements").read_bytes())
        groups = direct.pop("keychain-access-groups")
        self.assertEqual(direct, release)
        self.assertEqual(groups, ["$(AppIdentifierPrefix)app.tallhorn"])

    def test_the_developer_id_export_signs_automatically_for_developer_id(self):
        options = plistlib.loads((APP / "config/ExportOptions-DeveloperID.plist").read_bytes())
        self.assertEqual(options["method"], "developer-id")
        self.assertEqual(options["signingStyle"], "automatic")
        self.assertEqual(options["destination"], "export")


class StandIns(unittest.TestCase):
    """What keeps the tests of this file from running a real build, signature, upload or request."""

    def test_a_run_finds_stand_ins_only_for_what_signs_or_reaches_the_network(self):
        checkout = Checkout(self)
        for name in (*STAND_INS, "productsign", "pkgutil", "sudo", "osascript", "xcbeautify", "ssh", "python3"):
            with self.subTest(tool=name):
                found = shutil.which(name, path=str(checkout.tools))
                expected = checkout.root / "stand-in" if name in STAND_INS else None
                self.assertEqual(found and Path(found).resolve(), expected)

    def test_a_call_without_an_answer_fails_the_test(self):
        """Also where the script drops what the tool says, or goes on after a failure."""
        for name in ("codesign", "hdiutil", "otool", "security", "spctl", "xcodebuild", "xcodegen", "xcrun"):
            with self.subTest(tool=name):
                checkout = Checkout(self)
                checkout.equip(bundle(checkout.root / "Made.app"))
                checkout.stand_in(name, 'unexpected "$@"')
                with self.assertRaisesRegex(AssertionError, f"no answer for: {name} "):
                    checkout.run("dmg")

    def test_a_tool_nobody_thought_of_isnt_found(self):
        checkout = Checkout(self)
        checkout.script.write_text("#!/bin/bash\nproductsign --sign someone\n")
        with self.assertRaisesRegex(AssertionError, "without a stand-in: .*productsign: command not found"):
            checkout.run("dmg")

    def test_a_tool_named_by_its_whole_path_is_seen(self):
        for line in ("/usr/bin/xcrun submit", 'x=$("/usr/bin/security" find-identity)', "PATH=/usr/bin:$PATH",
                     "command -p codesign", "$(xcode-select -p)/usr/bin/xcodebuild", "/opt/homebrew/bin/gh",
                     "/usr/bin/security import x -T /usr/bin/codesign"):
            with self.subTest(line=line):
                self.assertNotEqual(ways_around_the_stand_ins(line), [])
        for line in ('/usr/libexec/PlistBuddy -c "Set :teamID $team"', "ln -s /Applications x", '"$app/Contents/MacOS"',
                     "# /usr/bin/xcrun", "security import x -T /usr/bin/codesign -T /usr/bin/security"):
            with self.subTest(line=line):
                self.assertEqual(ways_around_the_stand_ins(line), [])


# How a team is written where a tool reads it. These two in any case: so are the names, and "ten letters and digits".
TEAM_SETTING = re.compile(
    # project.yml, an .xcconfig file, the command line, an Xcode project; a condition ([sdk=macosx*]) may stand between.
    r"DEVELOPMENT_?TEAM(?:\[[^\]\n]*\])?[\"']?[ \t]*[:=][ \t]*[\"']?([A-Z0-9]{10})(?![A-Z0-9_])"
    # The options of an export, and an app's entitlements.
    r"|<key>\s*(?:teamID|com\.apple\.developer\.team-identifier)\s*</key>\s*<string>\s*([A-Z0-9]{10})\s*</string>", re.IGNORECASE)
TEAM_ELSEWHERE = re.compile(
    # --team-id X, APPLE_TEAM_ID: X, TEAM = "X"
    r"(?i:team)[\w-]*[\"']?[ \t]*[:= ][ \t]*[\"']?([A-Z0-9]{10})(?![A-Za-z0-9_])"
    # A certificate's name, and an app's identifier with the team in front.
    r"|(?:Developer ID \w+|Apple \w+|Mac Developer \w+): [^\n(]{0,80}\(([A-Z0-9]{10})\)"
    r"|(?<![A-Za-z0-9])([A-Z0-9]{10})\.(?:(?:app|com)\.[a-z]|(?:bison|tallhorn)\b)"
    # What a signature must satisfy.
    r"|subject\.OU\][ \t]*=[ \t]*[\"']?([A-Z0-9]{10})(?![A-Za-z0-9_])")


def teams_named(text: str) -> set:
    """Every Apple team a text names, but for the two this file invented."""
    found = itertools.chain(TEAM_SETTING.finditer(text), TEAM_ELSEWHERE.finditer(text))
    return {next(filter(None, match.groups())) for match in found} - {TEAM, OTHER_TEAM}


def section(text: str, *keys: str) -> list:
    """The lines under nested keys of project.yml, without comments (the system's Python reads no YAML)."""
    lines = [line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]
    for key in keys:
        indent = min(len(line) - len(line.lstrip()) for line in lines)
        start = lines.index(" " * indent + key + ":") + 1
        lines = list(itertools.takewhile(lambda line: len(line) - len(line.lstrip()) > indent, lines[start:]))
    return [line.strip() for line in lines]


class SigningTeam(unittest.TestCase):
    """The Apple team that signs is in no tracked file (AC16): a release reads it from a file Git ignores."""

    def test_the_search_knows_a_team_however_it_is_written(self):
        looks_real = "A1B2C3D4E5"
        for shape in (
            "      DEVELOPMENT_TEAM: {team}", '      DEVELOPMENT_TEAM: "{team}"', "DEVELOPMENT_TEAM = {team}",
            "DEVELOPMENT_TEAM[sdk=macosx*] = {team} // ours", "DEVELOPMENT_TEAM={team} \\", "'DEVELOPMENT_TEAM={team}'",
            "\t\t\t\tDEVELOPMENT_TEAM = {team};", "DevelopmentTeam = {team};",
            "<key>teamID</key>\n\t<string>{team}</string>", "<key>teamID</key><string> {team} </string>",
            "store-credentials x --team-id {team}", "APPLE_TEAM_ID: {team}", 'TEAM = "{team}"',
            '"Developer ID Application: Some One ({team})"', "Apple Distribution: Some One ({team})",
            "<string>{team}.app.tallhorn</string>", "group.{team}.tallhorn", "{team}.bison",
            'certificate leaf[subject.OU] = "{team}"', "certificate leaf[subject.OU] = {team}",
            "<key>com.apple.developer.team-identifier</key>\n\t<string>{team}</string>",
        ):
            with self.subTest(shape=shape):
                self.assertEqual(teams_named(shape.replace("{team}", looks_real)), {looks_real})
                self.assertEqual(teams_named(shape.replace("{team}", TEAM)), set())
        self.assertEqual(teams_named("DEVELOPMENT_TEAM = " + looks_real.lower()), {looks_real.lower()})
        for harmless in (
            'DEVELOPMENT_TEAM: ""', "DEVELOPMENT_TEAM = <your team ID>", "DEVELOPMENT_TEAM=$(RELEASE_TEAM)",
            "DEVELOPMENT_TEAM:\n  Release_01: x", "<key>teamID</key>\n\t<string></string>", "the team CERTIFICATE_2",
            "DEVELOPMENT_TEAM = A1B2C3D4E5F6", "Developer ID signing is reported broken (FB16835802)",
        ):
            with self.subTest(harmless=harmless):
                self.assertEqual(teams_named(harmless), set())

    def test_no_tracked_file_names_a_signing_team(self):
        listed = subprocess.run(["git", "ls-files", "-z"], cwd=REPO, capture_output=True, check=True)
        paths = [REPO / name for name in listed.stdout.decode("utf-8").split("\0") if name]
        files = [path for path in paths if path.is_file()]
        self.assertGreater(len(files), 1000)
        for name in ("project.yml", "config/Release.xcconfig", "config/ExportOptions-DeveloperID.plist",
                     "scripts/" + RELEASE.name):
            self.assertIn(APP / name, files)
        # Only the files' names: a failure mustn't print the team, since builds on GitHub have public logs.
        guilty = [str(path.relative_to(REPO)) for path in files if teams_named(path.read_bytes().decode("latin-1"))]
        self.assertEqual(guilty, [])

    def test_git_ignores_the_local_team_file(self):
        ignored = subprocess.run(["git", "check-ignore", "-v", "app/config/Team.local.xcconfig"], cwd=REPO,
                                 capture_output=True, encoding="utf-8")
        self.assertEqual(ignored.returncode, 0)
        # By the project's own list, not by this Mac's: the file must be ignored in every clone.
        self.assertRegex(ignored.stdout, r"^\.gitignore:\d+:")

    def test_the_release_configuration_reads_the_local_team_file(self):
        project = (APP / "project.yml").read_text(encoding="utf-8")
        self.assertEqual(section(project, "configFiles"), ["Release: config/Release.xcconfig"])
        settings = [line.strip() for line in (APP / "config/Release.xcconfig").read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.strip().startswith("//")]
        # "include?", so that a clone without the file still builds.
        self.assertEqual(settings, ['#include? "Team.local.xcconfig"'])
        # A team in the project's own settings would win over that file. Only Debug has one, and it's empty.
        for keys in (("settings", "base"), ("settings", "configs", "Release")):
            under = section(project, *keys)
            self.assertIn("CODE_SIGN_STYLE", " ".join(under))  # the right lines were read
            self.assertNotIn("DEVELOPMENT_TEAM", " ".join(under))
        self.assertIn('DEVELOPMENT_TEAM: ""', section(project, "settings", "configs", "Debug"))
        code = [line for line in project.splitlines() if not line.lstrip().startswith("#")]
        self.assertEqual(sum("DEVELOPMENT_TEAM" in line for line in code), 1)

    def assert_stops_without_a_team(self, checkout: Checkout, team_config) -> None:
        kept = checkout.app / "build/release-dmg/kept"
        kept.parent.mkdir(parents=True, exist_ok=True)
        kept.write_text("an earlier build")
        result = checkout.run("dmg", team_config=team_config)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (1, "", NO_TEAM + "\n"))
        self.assertEqual(result.calls, [])
        self.assertTrue(kept.exists())

    def test_without_a_team_file_the_script_says_which_one_to_make(self):
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"))
        self.assert_stops_without_a_team(checkout, team_config=None)
        # A file that isn't there doesn't send the script to another one.
        checkout.local_team_file.write_text(f"DEVELOPMENT_TEAM = {TEAM}\n")
        self.assert_stops_without_a_team(checkout, team_config=checkout.root / "nowhere.xcconfig")

    def test_a_team_that_isnt_ten_letters_and_digits_is_refused(self):
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"))
        for name, line in {
            "no line": "// nothing here", "another setting": f"CODE_SIGN_STYLE = {TEAM}", "empty": "DEVELOPMENT_TEAM =",
            "nine": f"DEVELOPMENT_TEAM = {TEAM[:9]}", "eleven": f"DEVELOPMENT_TEAM = {TEAM}0",
            "lowercase": f"DEVELOPMENT_TEAM = {TEAM.lower()}", "a space inside": "DEVELOPMENT_TEAM = INVEN ED00",
            "ten and a space inside": "DEVELOPMENT_TEAM = INVENT ED00", "a dash": "DEVELOPMENT_TEAM = INVENTED-0",
            "an accent": "DEVELOPMENT_TEAM = INVENTÉD00", "the placeholder": "DEVELOPMENT_TEAM = <your team ID>",
            "a comment": f"// DEVELOPMENT_TEAM = {TEAM}",
        }.items():
            with self.subTest(team=name):
                checkout.team_file.write_text(line + "\n", encoding="utf-8")
                self.assert_stops_without_a_team(checkout, team_config=checkout.team_file)

    def test_the_team_file_may_be_named_from_the_folder_the_script_is_called_from(self):
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"))
        elsewhere = checkout.root / "some where"
        elsewhere.mkdir()
        (elsewhere / "mine.xcconfig").write_text(f"DEVELOPMENT_TEAM = {TEAM}")  # no line break at the end
        result = checkout.run("dmg", team_config="mine.xcconfig", cwd=elsewhere)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(checkout.exported_options()["teamID"], TEAM)

    def test_the_build_gets_the_team_and_nobody_reads_it_in_the_log(self):
        """GitHub's logs are public, and xcodebuild prints its command line. The team of the file TEAM_CONFIG names wins
        over the local one."""
        for local_team, names_a_file in ((TEAM, False), (OTHER_TEAM, True)):
            with self.subTest(names_a_file=names_a_file):
                checkout = Checkout(self)
                checkout.equip(bundle(checkout.root / "Made.app"))
                checkout.local_team_file.write_text(f"DEVELOPMENT_TEAM = {local_team}\n")
                result = checkout.run("dmg", team_config=checkout.team_file if names_a_file else None)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(checkout.exported_options()["teamID"], TEAM)

                archive, export = result.of("xcodebuild")
                given = dict(word.split("=", 1) for word in archive if "=" in word).get("DEVELOPMENT_TEAM")
                if names_a_file:
                    # Xcode puts an environment variable's value where a setting says $(ITS_NAME).
                    environment = dict(line.split("=", 1) for line in
                                       (checkout.records / "archive.env").read_text().splitlines() if "=" in line)
                    given = re.sub(r"\$\((\w+)\)", lambda name: environment.get(name[1], ""), given or "")
                    self.assertEqual(given, TEAM)
                else:
                    self.assertIsNone(given)  # Release.xcconfig reads the local file.

                self.assertIn("Command line invocation: xcodebuild", result.stdout)
                for text in (*archive, *export, result.stdout, result.stderr):
                    self.assertNotIn(TEAM, text)
                    self.assertNotIn(OTHER_TEAM, text)


# Everything that looks like the address and isn't. None: the key isn't there.
NOT_THE_ADDRESS = {
    "no key": None, "empty": "", "another scheme": "http://tallhorn.app/latest.json", "only a scheme": "https:",
    "no scheme": "tallhorn.app/latest.json", "a trailing slash": LATEST + "/", "a line break at its end": LATEST + "\n",
    "a space before it": " " + LATEST, "a query": LATEST + "?v=1.3.0", "a capital": "https://Tallhorn.app/latest.json",
    "another host": "https://www.tallhorn.app/latest.json", "another page": "https://tallhorn.app/download",
    "another letter for the dot": "https://tallhorn.app/latest-json", "a list of it": [LATEST],
    "the unexpanded setting": "$(LATEST_VERSION_URL)",
}


class CheckAddress(unittest.TestCase):
    """Every copy ever downloaded asks at one address, so the build for the disk image has exactly that (AC14)."""

    def setUp(self):
        # No team and no answer from any stand-in: the check needs neither Xcode nor the network.
        self.checkout = Checkout(self)
        self.folders = itertools.count()

    def made(self, **app) -> Path:
        return bundle(self.checkout.root / f"made {next(self.folders)}/Tallhorn.app", **app)

    def check(self, app, cwd=None) -> Run:
        result = self.checkout.run("check-address", str(app), team_config=None, cwd=cwd)
        self.assertEqual((result.stdout, result.calls), ("", []))
        return result

    def assert_refuses(self, result: Run) -> None:
        self.assertEqual((result.returncode, result.stderr), (1, NO_ADDRESS + "\n"))

    def test_it_refuses_an_app_without_exactly_the_address(self):
        for name, address in NOT_THE_ADDRESS.items():
            with self.subTest(address=name):
                # The address in the binary doesn't make up for it: the app reads its Info.plist.
                self.assert_refuses(self.check(self.made(address=address, binary=LATEST.encode())))

    def test_it_accepts_an_app_with_the_address(self):
        for binary_plist in (False, True):
            with self.subTest(binary_plist=binary_plist):
                result = self.check(self.made(binary_plist=binary_plist))
                self.assertEqual((result.returncode, result.stderr), (0, ""))

    def test_it_refuses_an_app_whose_info_plist_cant_be_read(self):
        for name, change in {
            "no app": lambda info: shutil.rmtree(info.parent.parent),
            "no Info.plist": lambda info: info.unlink(),
            "an empty Info.plist": lambda info: info.write_bytes(b""),
            "half an Info.plist": lambda info: info.write_bytes(info.read_bytes()[:-60]),
        }.items():
            with self.subTest(app=name):
                app = self.made()
                change(app / "Contents/Info.plist")
                result = self.check(app)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)

    def test_the_app_may_be_named_from_the_folder_the_script_is_called_from(self):
        elsewhere = self.checkout.root / "some where"
        bundle(elsewhere / "Good.app")
        bundle(elsewhere / "Bad.app", address="")
        self.assertEqual(self.check("Good.app", cwd=elsewhere).returncode, 0)
        self.assert_refuses(self.check("Bad.app", cwd=elsewhere))

    def test_check_address_needs_an_app_and_nothing_else(self):
        app = str(self.made())
        for args in [(), ("",), (app, ""), (app, "dmg"), (app, "mas"), (app, app)]:
            with self.subTest(args=args):
                result = self.checkout.run("check-address", *args, team_config=None)
                self.assertEqual((result.returncode, result.stdout), (64, ""))
                self.assertRegex(result.stderr, r"^usage: ")


def app_version_texts(test: str) -> list:
    """The texts the app's own test of that name reads as versions, or refuses, so that both sides keep one rule."""
    source = (APP / "Packages/SuiteKit/Tests/SuiteUpdatesTests/AppVersionTests.swift").read_text(encoding="utf-8")
    source = source[source.index(f'"{test}"'):]
    source = source[source.index("arguments: [") + len("arguments: ["):source.index("])\nfunc ")]
    code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("//"))
    return [re.sub(r"\\u\{(\w+)\}", lambda code: chr(int(code[1], 16)), text).replace("\\n", "\n")
            for text in re.findall(r'"((?:[^"\\]|\\.)*)"', code)]


class LatestFile(unittest.TestCase):
    """latest.json names the app it lies beside (AC15), by the rules every downloaded app reads it with (AC10)."""

    def setUp(self):
        self.checkout = Checkout(self)  # As for CheckAddress: no team, and no stand-in answers.
        self.file = self.checkout.root / "latest.json"
        self.folders = itertools.count()

    def write(self, file=None, **app) -> Run:
        made = bundle(self.checkout.root / f"made {next(self.folders)}/Tallhorn.app", **app)
        return self.checkout.run("write-latest", str(made), str(file or self.file), team_config=None)

    def test_latest_json_holds_the_apps_version_and_minimum_macos(self):
        for binary_plist in (False, True):
            with self.subTest(binary_plist=binary_plist):
                result = self.write(version="1.4.0", minimum="15.0", binary_plist=binary_plist)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
                # As SPEC.md gives it, keys in order.
                self.assertEqual(self.file.read_text().rstrip("\n"), '{"minimumMacOS":"15.0","version":"1.4.0"}')
        # Over an earlier, longer file.
        self.file.write_text('{"minimumMacOS":"15.0","version":"1.4.0"}\n' * 3)
        self.assertEqual(self.write(version="2.0", minimum="26.4").returncode, 0)
        self.assertEqual(json.loads(self.file.read_text()), {"minimumMacOS": "26.4", "version": "2.0"})

    def test_it_writes_every_version_the_app_reads(self):
        texts = app_version_texts("accepts two or three numbers of one to four digits, and keeps them as written")
        self.assertIn("9999.9999.9999", texts)
        for text in (*texts, "1.10.0"):
            for version, minimum in ((text, "15.0"), ("1.3.0", text)):
                with self.subTest(version=version, minimum=minimum):
                    self.assertEqual(self.write(version=version, minimum=minimum).returncode, 0)
                    self.assertEqual(json.loads(self.file.read_text()), {"version": version, "minimumMacOS": minimum})

    def test_it_refuses_every_version_the_app_would_refuse(self):
        texts = app_version_texts("refuses anything but two or three short numbers")
        for text in ("1", "1.2.3.4", "01.4", "1.4.0-beta", "99999.0", "١.٤.٠", "1.4\n"):
            self.assertIn(text, texts)
        for text in (*texts, "1.3.0-beta", '1.3.0","url":"x', "1.3.0\n9.9.9", None):
            for version, minimum in ((text, "15.0"), ("1.3.0", text)):
                with self.subTest(version=version, minimum=minimum):
                    result = self.write(version=version, minimum=minimum)
                    wrote = self.file.exists()
                    self.file.unlink(missing_ok=True)
                    self.assertEqual((result.returncode, result.stdout, wrote), (1, "", False))
                    self.assertIn("latest.json", result.stderr)

    def test_without_an_app_or_a_folder_to_write_to_it_fails(self):
        nowhere = self.checkout.root / "nowhere"
        result = self.checkout.run("write-latest", str(nowhere / "Tallhorn.app"), str(self.file), team_config=None)
        self.assertEqual(result.returncode, 1)
        self.assertFalse(self.file.exists())
        self.assertNotEqual(self.write(file=nowhere / "latest.json").returncode, 0)

    def test_both_paths_may_be_named_from_the_folder_the_script_is_called_from(self):
        elsewhere = self.checkout.root / "some where"
        bundle(elsewhere / "Tallhorn.app", version="1.4.0")
        result = self.checkout.run("write-latest", "Tallhorn.app", "new est.json", team_config=None, cwd=elsewhere)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(json.loads((elsewhere / "new est.json").read_text())["version"], "1.4.0")

    def test_write_latest_needs_an_app_and_a_file(self):
        app = str(bundle(self.checkout.root / "Tallhorn.app"))
        for args in [(), (app,), ("", str(self.file)), (app, ""), (app, str(self.file), "more")]:
            with self.subTest(args=args):
                result = self.checkout.run("write-latest", *args, team_config=None)
                self.assertEqual((result.returncode, result.stdout), (64, ""))
                self.assertRegex(result.stderr, r"^usage: ")
                self.assertFalse(self.file.exists())


def build(test: unittest.TestCase, made=None, change=None, given=None, **stand_ins):
    """A whole build in a made-up checkout: the checkout, the run, and the folder the download is left in."""
    checkout = Checkout(test)
    app = bundle(checkout.root / "Made.app", **(made or {}))
    if change:
        change(app)
    checkout.equip(app, **stand_ins)
    return checkout, checkout.run("dmg", given=given), checkout.app / "build/release-dmg"


class WholeBuild(unittest.TestCase):
    """The download from its first line to its last, with stand-ins for Xcode's and Apple's tools. What those do for
    real (the signature, Apple's answer, Gatekeeper's) only a real build shows."""

    def build(self, *args, **stand_ins):
        return build(self, *args, **stand_ins)

    def assert_unfinished(self, result: Run, out: Path) -> None:
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("✓", result.stdout)
        self.assertFalse((out / "latest.json").exists())

    def assert_stops_before_exporting(self, result: Run, out: Path) -> None:
        self.assert_unfinished(result, out)
        (only,) = result.of("xcodebuild")
        self.assertIn("archive", only)
        self.assertFalse((out / "export").exists())
        self.assertEqual([call for call in result.of("xcrun") if "history" not in call], [])

    def test_it_stops_before_exporting_an_app_without_exactly_the_address(self):
        for name in ("no key", "empty", "a trailing slash", "the unexpanded setting"):
            with self.subTest(address=name):
                _, result, out = self.build({"address": NOT_THE_ADDRESS[name]}, stamps_address=False)
                self.assert_stops_before_exporting(result, out)
                self.assertEqual(result.stderr, NO_ADDRESS + "\n")

    def test_it_stops_before_exporting_an_app_without_an_info_plist(self):
        _, result, out = self.build(change=lambda app: (app / "Contents/Info.plist").unlink(), stamps_address=False)
        self.assert_stops_before_exporting(result, out)

    def test_the_archive_is_given_the_address_and_the_downloads_entitlements(self):
        checkout, result, _ = self.build({"address": ""})
        self.assertEqual(result.returncode, 0, result.stderr)
        (archive,) = result.of("xcodebuild", "archive")
        self.assertEqual([word for word in archive if "LATEST_VERSION_URL" in word], [f"LATEST_VERSION_URL={LATEST}"])
        (entitlements,) = [word for word in archive if word.startswith("CODE_SIGN_ENTITLEMENTS=")]
        self.assertIn("/Bison-Direct.", entitlements)
        options = checkout.exported_options()
        self.assertEqual((options["method"], options["destination"]), ("developer-id", "export"))

    def test_it_ends_with_tallhorn_dmg_beside_latest_json_and_nothing_published(self):
        # Versions the project doesn't have: the file must come from the app, not from the project's settings.
        _, result, out = self.build({"version": "7.8.9", "minimum": "15.4"})
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual([path for path in out.rglob("*.dmg")], [out / "Tallhorn.dmg"])
        self.assertEqual(json.loads((out / "latest.json").read_text()), {"minimumMacOS": "15.4", "version": "7.8.9"})
        self.assertTrue(result.stdout.rstrip("\n").endswith("signed, notarized and stapled. Nothing is published."))

        # The image: made, signed with the certificate that was found, sent to Apple, stapled, then judged.
        image = [call for call in result.calls if any(word.endswith("/Tallhorn.dmg") for word in call)]
        self.assertEqual([call[0] for call in image], ["hdiutil", "codesign", "xcrun", "xcrun", "xcrun", "spctl"])
        _, signed, sent, stapled, checked, judged = image
        self.assertEqual(signed[1:3], ["--sign", "D" * 40])
        self.assertEqual([call[2] for call in (sent, stapled, checked)], ["submit", "staple", "validate"])
        self.assertIn("open", judged)
        # The app and the image: an hour each for Apple's answer.
        submissions = result.of("xcrun", "submit")
        self.assertEqual([call[call.index("--timeout") + 1] for call in submissions], ["60m", "60m"])

    def test_it_stops_at_an_entitlement_nobody_asked_for(self):
        for key, value in {
            "com.apple.security.cs.disable-library-validation": True,
            # Switched off it does nothing, but nobody asked for it, so something else changed the app.
            "com.apple.security.cs.allow-dyld-environment-variables": False,
            # A name that only begins like an allowed one.
            "com.apple.application-identifier.more": "x",
        }.items():
            with self.subTest(key=key, value=value):
                _, result, out = self.build(signed_with={key: value})
                self.assert_unfinished(result, out)
                self.assertEqual(result.stderr, f"the signed app has an entitlement nobody asked for: {key}\n")
                # Before Apple gets it, or anything is packaged.
                self.assertEqual([call[2] for call in result.of("xcrun")], ["history"])
                self.assertEqual(result.of("hdiutil"), [])

    def test_it_stops_at_an_app_signed_under_another_name(self):
        for key, value in (
            ("com.apple.application-identifier", f"{TEAM}.app.tallhorn2"),
            ("com.apple.application-identifier", f"{TEAM}.*"),
            ("keychain-access-groups", [f"{TEAM}.app.other"]),
            ("keychain-access-groups", [f"{TEAM}.app.tallhorn", f"{TEAM}.*"]),
        ):
            with self.subTest(key=key, value=value):
                _, result, out = self.build(signed_with={key: value})
                self.assert_unfinished(result, out)
                self.assertIn("isn't app.tallhorn's: check the profile", result.stderr)
                self.assertNotIn(TEAM, result.stderr)
                # Before Apple gets it, or anything is packaged.
                self.assertEqual([call[2] for call in result.of("xcrun")], ["history"])
                self.assertEqual(result.of("hdiutil"), [])

    def test_the_entitlements_it_compares_with_are_those_the_archive_is_signed_with(self):
        """What signing adds by itself, the app's and the team's name, is fine: every other build in here has both."""
        _, result, _ = self.build()
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        (archive,) = result.of("xcodebuild", "archive")
        (signed,) = [word.split("=", 1)[1] for word in archive if word.startswith("CODE_SIGN_ENTITLEMENTS=")]
        self.assertEqual([call[-1] for call in result.of("plutil") if call[-1].startswith("Apps/")], [signed])

    def test_it_stops_when_gatekeeper_doesnt_accept_the_app_or_the_image(self):
        for what in ("exec", "open"):
            with self.subTest(what=what):
                _, result, out = self.build(gatekeeper={what: "Unnotarized Developer ID"})
                self.assert_unfinished(result, out)
                self.assertIn("Gatekeeper", result.stderr)

    def test_where_gatekeeper_is_off_codesign_is_asked_for_the_tickets(self):
        """GitHub's Macs: there spctl accepts everything, notarized or not."""
        _, result, out = self.build(gatekeeper_on=False)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        asked = result.of("codesign", "--check-notarization")
        self.assertEqual([Path(call[-1]).name for call in asked], ["Tallhorn.app", "Tallhorn.dmg"])
        for call in asked:
            # What it has to find, and not only a signature that's whole.
            self.assertIn("-R=notarized", call)
            self.assertIn("--verify", call)
        self.assertTrue((out / "latest.json").exists())

    def test_where_gatekeeper_is_off_it_stops_at_an_app_or_image_without_a_ticket(self):
        for file in ("Tallhorn.app", "Tallhorn.dmg"):
            with self.subTest(file=file):
                _, result, out = self.build(gatekeeper_on=False, without_a_ticket=file)
                self.assert_unfinished(result, out)
                self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)
                self.assertIn("Gatekeeper", result.stderr)

    def test_it_stops_at_a_version_the_app_couldnt_read(self):
        _, result, out = self.build({"version": "1.3.0-beta"})
        self.assert_unfinished(result, out)

    def test_a_busy_hdiutil_is_tried_three_times(self):
        _, result, out = self.build(image_failures=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.of("hdiutil", "create")), 3)
        self.assertTrue((out / "Tallhorn.dmg").is_file())

        _, result, out = self.build(image_failures=3)
        self.assert_unfinished(result, out)
        self.assertEqual(len(result.of("hdiutil", "create")), 3)
        self.assertEqual(result.of("codesign", "--sign"), [])

    def test_a_lost_connection_to_apple_is_tried_three_times(self):
        _, result, out = self.build(uploads_lost=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Three times the app, then the image once.
        self.assertEqual([Path(call[3]).suffix for call in result.of("xcrun", "submit")], [".zip"] * 3 + [".dmg"])
        self.assertEqual(result.of("sleep"), [["sleep", "30"]] * 2)
        self.assertTrue((out / "Tallhorn.dmg").is_file())

        _, result, out = self.build(uploads_lost=3)
        self.assert_unfinished(result, out)
        self.assertEqual(len(result.of("xcrun", "submit")), 3)
        self.assertRegex(result.stderr, r"notarization failed for Bison-[0-9.]+\.zip\n\Z")
        self.assertEqual(result.of("hdiutil"), [])


# What GitHub's Mac is given and the maintainer's own Mac finds in its keychain (PLAN.md, Task 3.2). All invented.
KEY = {"ASC_KEY_PATH": "/made up/AuthKey.p8", "ASC_KEY_ID": "made-up-id", "ASC_ISSUER_ID": "made-up-issuer"}
PROFILE = "00000000-1111-2222-3333-444444444444"


class OnGitHub(unittest.TestCase):
    """What the release workflow hands the script: a key for Apple's notary service, and a profile to sign with. Without
    them it works as on the maintainer's Mac."""

    def questions(self, result: Run) -> list:
        """Every call to Apple's notary service."""
        return [call for call in result.of("xcrun") if call[2] in ("history", "submit", "log")]

    def test_apple_is_asked_with_the_key_when_it_is_given_else_with_the_keychains_login(self):
        login = {"--keychain-profile": "test-profile"}
        key = {"--key": KEY["ASC_KEY_PATH"], "--key-id": KEY["ASC_KEY_ID"], "--issuer": KEY["ASC_ISSUER_ID"]}
        empty = dict.fromkeys(KEY, "")  # Secrets nobody set.
        for name, given, expected in (("key", KEY, key), ("no key", {}, login), ("empty", empty, login)):
            # A build Apple accepts, and one it refuses, after which the script asks why.
            for answer, asked in {"Accepted": ["history", "submit", "submit"],
                                  "Invalid": ["history", "submit", "log"]}.items():
                with self.subTest(given=name, answer=answer):
                    _, result, _ = build(self, given=given, apple_says=answer)
                    self.assertEqual(result.returncode, 0 if answer == "Accepted" else 1, result.stderr)
                    self.assertEqual([call[2] for call in self.questions(result)], asked)
                    for call in self.questions(result):
                        options = {word: value for word, value in zip(call, call[1:]) if word in {**login, **key}}
                        self.assertEqual(options, expected)

    def test_a_part_of_the_key_stops_the_script_before_it_asks_anyone(self):
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"))
        kept = checkout.app / "build/release-dmg/kept"
        kept.parent.mkdir(parents=True)
        kept.write_text("an earlier build")
        for parts in (*itertools.combinations(KEY, 1), *itertools.combinations(KEY, 2)):
            # On GitHub, a secret nobody set is an empty text.
            for others in ({}, dict.fromkeys(KEY, "")):
                with self.subTest(parts=parts, others=others):
                    result = checkout.run("dmg", given={**others, **{name: KEY[name] for name in parts}})
                    self.assertEqual((result.returncode, result.stdout, result.calls), (1, "", []))
                    (sentence,) = result.stderr.splitlines()
                    for name, value in KEY.items():
                        self.assertIn(name, sentence)
                        self.assertNotIn(value, sentence)
                    self.assertTrue(kept.exists())

    def test_a_key_apple_refuses_has_a_sentence_of_its_own(self):
        """The keychain's login, which it names without a key, is nothing anyone could store on GitHub's Mac."""
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"))
        checkout.stand_in("xcrun", '[ "$2" = history ] || unexpected "$@"; echo "HTTP 401" >&2; exit 1')
        result = checkout.run("dmg", given=KEY)
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        (sentence,) = result.stderr.splitlines()
        for name, value in KEY.items():
            self.assertIn(name, sentence)
            self.assertNotIn(value, sentence)
        self.assertNotIn("keychain", sentence)
        self.assertEqual(result.of("xcodegen") + result.of("xcodebuild"), [])

    def settings(self, archive: list) -> dict:
        return dict(word.split("=", 1) for word in archive if "=" in word)

    def assert_no_package_is_told_how_to_sign(self, result: Run) -> None:
        """A setting on the command line reaches the packages too, and their resource bundles then want a team."""
        for call in result.of("xcodebuild"):
            for name in self.settings(call):
                self.assertNotRegex(name, r"^(CODE_SIGN_(STYLE|IDENTITY)|PROVISIONING_PROFILE)")

    def test_with_a_profile_xcode_signs_with_it_and_manages_nothing(self):
        checkout, result, _ = build(self, given={"DIRECT_PROFILE_SPECIFIER": PROFILE})
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        archive, export = result.of("xcodebuild")
        settings = self.settings(archive)
        self.assertEqual({name: value for name, value in settings.items() if name.startswith("APP_")}, {
            "APP_SIGN_STYLE": "Manual", "APP_SIGN_IDENTITY": "Developer ID Application",
            "APP_PROFILE_SPECIFIER": PROFILE})
        self.assert_no_package_is_told_how_to_sign(result)
        self.assertEqual([word for word in archive + export if word.startswith("-allowProvisioning")], [])

        options = checkout.exported_options()
        self.assertEqual(options["signingStyle"], "manual")
        self.assertEqual(options["signingCertificate"], "Developer ID Application")
        self.assertEqual(options["provisioningProfiles"], {"app.tallhorn": PROFILE})
        # The rest as ever.
        self.assertEqual((options["method"], options["destination"]), ("developer-id", "export"))
        self.assertEqual((options["teamID"], settings["LATEST_VERSION_URL"]), (TEAM, LATEST))

    def test_without_a_profile_signing_is_automatic(self):
        for name, given in {"no profile": {}, "an empty one": {"DIRECT_PROFILE_SPECIFIER": ""}, "a key": KEY}.items():
            with self.subTest(given=name):
                checkout, result, _ = build(self, given=given)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                archive, export = result.of("xcodebuild")
                self.assertIn("-allowProvisioningUpdates", archive)
                self.assertIn("-allowProvisioningUpdates", export)
                self.assertNotIn("APP_", " ".join(self.settings(archive)))
                self.assert_no_package_is_told_how_to_sign(result)
                options = checkout.exported_options()
                self.assertEqual(options["signingStyle"], "automatic")
                self.assertEqual({"provisioningProfiles", "signingCertificate"} & set(options), set())

    def test_a_whole_build_with_all_it_is_given_there(self):
        checkout = Checkout(self)
        checkout.equip(bundle(checkout.root / "Made.app"), gatekeeper_on=False)
        checkout.local_team_file.write_text(f"DEVELOPMENT_TEAM = {TEAM}\n")
        result = checkout.run("dmg", team_config=None, given={**KEY, "DIRECT_PROFILE_SPECIFIER": PROFILE})
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertTrue((checkout.app / "build/release-dmg/Tallhorn.dmg").is_file())
        # The log is public.
        for secret in (TEAM, *KEY.values()):
            self.assertNotIn(secret, result.stdout)


class SigningSettings(unittest.TestCase):
    """How project.yml passes the signing on: to the app, and to nothing else."""

    AUTOMATIC = {"APP_SIGN_STYLE": "Automatic", "APP_SIGN_IDENTITY": "Apple Development", "APP_PROFILE_SPECIFIER": '""'}

    def setUp(self):
        self.project = (APP / "project.yml").read_text(encoding="utf-8")

    def under(self, *keys: str) -> dict:
        return dict(line.split(": ", 1) for line in section(self.project, *keys) if ": " in line)

    def test_only_the_app_is_handed_the_three_settings(self):
        release = self.under("targets", "Bison", "settings", "configs", "Release")
        for name, value in {**self.AUTOMATIC, "CODE_SIGN_STYLE": "$(APP_SIGN_STYLE)",
                            "CODE_SIGN_IDENTITY": "$(APP_SIGN_IDENTITY)",
                            "PROVISIONING_PROFILE_SPECIFIER": "$(APP_PROFILE_SPECIFIER)"}.items():
            self.assertEqual(release.get(name), value, name)
        # Nowhere else: each is set once and used once, above.
        code = "\n".join(line for line in self.project.splitlines() if not line.lstrip().startswith("#"))
        for name in self.AUTOMATIC:
            self.assertEqual(len(re.findall(rf"\b{name}\b", code)), 2, name)
        # The profile of the export is for this bundle.
        base = self.under("targets", "Bison", "settings", "base")
        self.assertEqual(base["PRODUCT_BUNDLE_IDENTIFIER"], "app.tallhorn")

    def test_the_apps_archive_doesnt_build_the_helper(self):
        """It would want a development certificate, which GitHub's Mac doesn't have."""
        builds = self.under("schemes", "Bison", "build", "targets")
        self.assertRegex(builds["Bison"], r"\ball\b|\barchive\b")
        self.assertNotRegex(builds.get("bison-mcp", ""), r"\ball\b|\barchive\b")
        # An app's dependencies are archived with it.
        dependencies = section(self.project, "targets", "Bison", "dependencies")
        self.assertIn("product: BisonUI", dependencies)
        self.assertNotIn("bison-mcp", " ".join(dependencies))


# Where the newest version's file is: the whole address, or its file name in a string of its own, to be joined later.
ADDRESS = re.compile(r'tallhorn\.app/latest|"[^"\n]*latest\.json', re.IGNORECASE)


class UpdateChecks(unittest.TestCase):
    """Only the build for the disk image has an address to ask for a newer version; builds from source have none (spec:
    UPD-03)."""

    def test_no_swift_source_holds_the_address(self):
        for line in ('URL(string: "https://tallhorn.app/latest.json")', "// see tallhorn.app/latest.json",
                     'site.appending(path: "latest.json")'):
            self.assertRegex(line, ADDRESS)
        self.assertNotRegex('URL(string: "https://tallhorn.app/download")', ADDRESS)

        listed = subprocess.run(
            ["git", "ls-files", "--", "*.swift"], cwd=APP, capture_output=True, text=True, check=True)
        paths = [line for line in listed.stdout.splitlines() if "Tests/" not in line and (APP / line).exists()]
        self.assertGreater(len(paths), 250)
        self.assertEqual([path for path in paths if ADDRESS.search((APP / path).read_text(encoding="utf-8"))], [])

    def test_a_plain_build_has_no_address(self):
        info = plistlib.loads((APP / "Apps/Bison/Info.plist").read_bytes())
        self.assertEqual(info["TallhornLatestVersionURL"], "$(LATEST_VERSION_URL)")
        project = (APP / "project.yml").read_text(encoding="utf-8")
        # One setting, for every configuration: a Release build from source has no address either.
        self.assertEqual(re.findall(r"^\s*LATEST_VERSION_URL:\s*(.*?)\s*$", project, re.MULTILINE), ['""'])
        self.assertEqual(
            re.findall(r"^\s*TallhornLatestVersionURL:\s*(.*?)\s*$", project, re.MULTILINE), ["$(LATEST_VERSION_URL)"])
        self.assertNotRegex(project, ADDRESS)


if __name__ == "__main__":
    unittest.main()
