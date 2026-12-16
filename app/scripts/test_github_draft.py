"""scripts/github-draft.sh, which puts the download in a draft release on GitHub, and the workflow that runs it (AC16).

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import itertools
import json
import re
import shlex
import shutil
import subprocess
import unittest
from pathlib import Path

from test_release import REPO, SCRIPTS, Checkout, Run

REPOSITORY = "tallhornapp/tallhorn"
VERSION = "1.3.0"
TOKEN = "an invented token"


class TaggedCheckout(Checkout):
    """What GitHub's Mac has when the script runs: a checkout at the commit a tag names, with `main` as GitHub has it.

    The checkout is a real Git repository in the temporary folder. `git` writes down what it's asked and then answers
    for real, but only questions. `gh` is a stand-in with a made-up GitHub behind it.
    """

    source = SCRIPTS / "github-draft.sh"
    settings = ("project.yml",)
    real_tools = ("bash", "cat", "dirname", "grep", "head", "plutil", "sed")
    stand_ins = ("curl", "gh", "git")

    def __init__(self, test: unittest.TestCase, version=VERSION):
        super().__init__(test)
        self.version = version
        self.tag = f"v{version}"
        project = self.app / "project.yml"
        text, changed = re.subn(
            r'(MARKETING_VERSION: )"[^"\n]*"', rf'\g<1>"{version}"', project.read_text(encoding="utf-8"))
        if changed != 1:
            raise AssertionError(f"project.yml has {changed} versions")
        project.write_text(text, encoding="utf-8")

        # main: before, tagged, after. "aside" is on another branch of GitHub's, "unpushed" nowhere there.
        self.commits = {}
        self.git("init", "-q", "-b", "main")
        for name in ("before", "tagged", "after"):
            self.commit(name)
        self.git("checkout", "-q", "-b", "other", self.commits["before"])
        self.commit("aside")
        self.git("checkout", "-q", "main")
        # As the checkout action leaves it: GitHub's branches under origin/, none of its own, HEAD at the commit.
        self.git("fetch", "-q", ".", "+refs/heads/*:refs/remotes/origin/*")
        self.commit("unpushed")
        self.git("checkout", "-q", "--detach", self.commits["tagged"])
        self.git("branch", "-q", "-D", "main", "other")
        self.stand_in("git", f"""\
case "$1" in
  merge-base | rev-parse) exec {shlex.quote(shutil.which("git"))} "$@" ;;
  *) unexpected "$@" ;;
esac""")

        self.notes = self.root / f"docs/release/notes/{version}.md"
        self.notes.parent.mkdir(parents=True)
        self.notes.write_text("What's new, for the people who download it.\n")
        self.image = self.app / "build/release-dmg/Tallhorn.dmg"
        self.latest = self.app / "build/release-dmg/latest.json"
        self.built()
        self.github = self.root / "github"
        self.github.mkdir()
        self.tag_names("tagged")
        self.releases("v1.2.0", "v1.1.0")
        self.answer_as_github()

    def git(self, *words: str) -> str:
        done = subprocess.run(["git", *words], cwd=self.root, env={**self.environment(), "PATH": "/usr/bin:/bin"},
                              capture_output=True, encoding="utf-8")
        if done.returncode:
            raise AssertionError(f"{words}: {done.stderr}")
        return done.stdout.strip()

    def commit(self, name: str) -> None:
        self.git("commit", "-q", "--allow-empty", "-m", name)
        self.commits[name] = self.git("rev-parse", "HEAD")

    def environment(self) -> dict:
        who = {f"GIT_{role}_{what}": value for role in ("AUTHOR", "COMMITTER")
               for what, value in (("NAME", "Someone"), ("EMAIL", "someone@example.com"))}
        return {**super().environment(), **who, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CEILING_DIRECTORIES": str(self.root.parent)}

    def built(self, says=None) -> None:
        """The two files the build leaves."""
        self.image.parent.mkdir(parents=True, exist_ok=True)
        self.image.write_text("a made-up disk image")
        self.latest.write_text(json.dumps({"minimumMacOS": "15.0", "version": self.version if says is None else says}))

    def tag_names(self, commit: str) -> None:
        """The commit the tag names on GitHub by now."""
        (self.github / "tag").write_text(self.commits[commit] + "\n")

    def a_branch_of_its_name_is_at(self, commit: str) -> None:
        """A branch can be called v1.3.0 too. Asked for that name alone, this GitHub answers with the branch."""
        (self.github / "branch").write_text(self.commits[commit] + "\n")

    def releases(self, *tags: str) -> None:
        """GitHub's releases, the newest first. A draft has the word behind its tag."""
        (self.github / "releases").write_text("".join(f"{tag}\n" for tag in tags))

    def answer_as_github(self, fails="nothing") -> None:
        """`fails`: the first words of the command GitHub has no answer for. The stand-in answers the script's two
        questions and takes a release; any other command, one that changes something above all, fails the test."""
        tag, branch, releases = (shlex.quote(str(self.github / name)) for name in ("tag", "branch", "releases"))
        self.stand_in("gh", f"""\
[ -n "$GH_TOKEN" ] || {{ echo "set the GH_TOKEN environment variable" >&2; exit 4; }}
case "$* " in {shlex.quote(fails)}*) echo "HTTP 502: Bad Gateway" >&2; exit 1 ;; esac
limit=30
for word; do
  case "$previous" in -L | --limit) limit="$word" ;; esac
  previous="$word"
done
drafts=
case " $* " in *" --exclude-drafts "*) drafts='/ draft$/d' ;; esac
case "$*" in
  "api repos/{REPOSITORY}/commits/tags/{self.tag} --jq .sha") /bin/cat {tag} ;;
  "api repos/{REPOSITORY}/commits/{self.tag} --jq .sha") /bin/cat {branch} 2>/dev/null || /bin/cat {tag} ;;
  "release list "*)
    case " $* " in *" --repo {REPOSITORY} "*) ;; *) unexpected "$@" ;; esac
    case " $* " in *" --json tagName --jq .[].tagName "*) ;; *) unexpected "$@" ;; esac
    /usr/bin/sed -e "$drafts" {releases} | /usr/bin/head -n "$limit" | /usr/bin/sed 's/ draft$//' ;;
  "release create "*)
    echo "$3 draft" >> {releases}
    echo "https://github.com/{REPOSITORY}/releases/tag/untagged-made-up" ;;
  *) unexpected "$@" ;;
esac""")

    def run(self, *args: str, given=None, cwd=None) -> Run:
        """`given`: what differs in GitHub's environment; None leaves a variable out."""
        env = {**self.environment(), "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": REPOSITORY,
               "GITHUB_REF_TYPE": "tag", "GITHUB_REF_NAME": self.tag, "GH_TOKEN": TOKEN, **(given or {})}
        return self.execute(args, {name: value for name, value in env.items() if value is not None}, cwd)


def drafts_made(result: Run) -> list:
    return result.of("gh", "create")


class Draft(unittest.TestCase):
    """One draft for the project's own version, at its commit on main, or one sentence that says why not."""

    def assert_refuses(self, result: Run, sentence: str) -> None:
        self.assertEqual((result.returncode, result.stdout, result.stderr), (1, "", sentence + "\n"))
        self.assertEqual(drafts_made(result), [])

    def assert_refuses_before_and_after_the_build(self, checkout: TaggedCheckout, sentence: str, given=None) -> None:
        for mode in (("check",), ()):
            with self.subTest(mode=mode or "draft", given=given):
                result = checkout.run(*mode, given=given)
                self.assert_refuses(result, sentence)
                self.assertEqual(result.of("gh"), [])  # Nothing GitHub has to be asked for.

    def test_another_repository_is_refused(self):
        checkout = TaggedCheckout(self)
        for name in (None, "", "someone/tallhorn", "tallhornapp/tallhorn-beta", "tallhornapp"):
            self.assert_refuses_before_and_after_the_build(
                checkout, "this isn't tallhornapp/tallhorn", {"GITHUB_REPOSITORY": name})

    def test_a_run_that_isnt_for_a_tag_is_refused(self):
        checkout = TaggedCheckout(self)
        # A branch may have a version's name too.
        for kind in ("branch", "", None):
            self.assert_refuses_before_and_after_the_build(
                checkout, "this run isn't for a tag", {"GITHUB_REF_TYPE": kind})

    def test_a_tag_other_than_the_projects_version_is_refused(self):
        checkout = TaggedCheckout(self)
        for said in ("1.3.1", "1.3", "1.3.0-beta", "1.3.01", "11.3.0", "1x3x0", "2.0.0"):
            self.assert_refuses_before_and_after_the_build(
                checkout, f"the tag says {said}, the project says 1.3.0", {"GITHUB_REF_NAME": f"v{said}"})
        for name in ("1.3.0", "V1.3.0", "vv1.3.0", "v1.3.0 ", "", None):
            for mode in (("check",), ()):
                with self.subTest(mode=mode, tag=name):
                    result = checkout.run(*mode, given={"GITHUB_REF_NAME": name})
                    self.assertEqual((result.returncode, len(result.stderr.splitlines())), (1, 1))
                    self.assertEqual(result.of("gh"), [])

    def test_the_version_is_the_one_in_the_project(self):
        checkout = TaggedCheckout(self, version="7.8.9")
        self.assertEqual(checkout.run("check").returncode, 0)
        self.assert_refuses_before_and_after_the_build(
            checkout, "the tag says 1.3.0, the project says 7.8.9", {"GITHUB_REF_NAME": "v1.3.0"})
        result = checkout.run()
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual([call[3] for call in drafts_made(result)], ["v7.8.9"])

    def test_a_project_without_a_version_has_no_release(self):
        checkout = TaggedCheckout(self, version="")
        for mode in (("check",), ()):
            result = checkout.run(*mode, given={"GITHUB_REF_NAME": "v"})
            self.assertEqual((result.returncode, result.of("gh")), (1, []))

    def test_a_commit_that_isnt_on_main_is_refused(self):
        checkout = TaggedCheckout(self)
        for name in ("aside", "unpushed"):
            with self.subTest(commit=name):
                checkout.git("checkout", "-q", "--detach", checkout.commits[name])
                checkout.tag_names(name)
                self.assert_refuses_before_and_after_the_build(checkout, "this commit isn't on main")

    def test_a_checkout_that_doesnt_know_main_is_refused(self):
        """What a checkout of the tag alone would give."""
        checkout = TaggedCheckout(self)
        checkout.git("branch", "-q", "-r", "-D", "origin/main")
        self.assert_refuses_before_and_after_the_build(checkout, "this commit isn't on main")

    def test_a_version_without_notes_is_refused(self):
        checkout = TaggedCheckout(self)
        sentence = "no release notes: write docs/release/notes/1.3.0.md"
        checkout.notes.write_text("")
        self.assert_refuses_before_and_after_the_build(checkout, sentence)
        # Another version's don't count.
        checkout.notes.rename(checkout.notes.with_name("1.2.0.md")).write_text("What was new.")
        self.assert_refuses_before_and_after_the_build(checkout, sentence)

    def test_the_check_before_the_build_needs_no_built_file_and_nothing_from_github(self):
        checkout = TaggedCheckout(self)
        shutil.rmtree(checkout.app / "build")
        for commit in ("before", "tagged", "after"):  # main may have moved on, or not.
            with self.subTest(commit=commit):
                checkout.git("checkout", "-q", "--detach", checkout.commits[commit])
                result = checkout.run("check", given={"GH_TOKEN": None})
                self.assertEqual((result.returncode, result.stderr, result.of("gh")), (0, "", []))

    def test_a_missing_file_is_refused(self):
        checkout = TaggedCheckout(self)
        for file in (checkout.image, checkout.latest):
            for name, change in (("missing", Path.unlink), ("empty", lambda path: path.write_text(""))):
                with self.subTest(file=file.name, state=name):
                    checkout.built()
                    change(file)
                    self.assert_refuses(checkout.run(), "Tallhorn.dmg or latest.json is missing")

    def test_a_latest_json_for_another_version_is_refused(self):
        checkout = TaggedCheckout(self)
        for says in ("1.2.9", "1.3", "1.3.0-beta", "1.3.01"):
            with self.subTest(says=says):
                checkout.built(says=says)
                self.assert_refuses(checkout.run(), f"latest.json says {says}, the project says 1.3.0")

    def test_a_latest_json_without_a_version_is_refused(self):
        checkout = TaggedCheckout(self)
        for text in ("{}", "1.3.0", '{"version":', '["1.3.0"]', '{"minimumMacOS":"1.3.0"}'):
            with self.subTest(text=text):
                checkout.latest.write_text(text)
                result = checkout.run()
                self.assertRegex(result.stderr, r"\Alatest\.json says .*, the project says 1\.3\.0\n\Z")
                self.assert_refuses(result, result.stderr.rstrip("\n"))

    def test_a_tag_moved_during_the_build_is_refused(self):
        checkout = TaggedCheckout(self)
        for commit in ("before", "after", "aside"):
            with self.subTest(commit=commit):
                checkout.tag_names(commit)
                self.assert_refuses(checkout.run(), "v1.3.0 was moved to another commit during the build")

    def test_a_branch_with_the_tags_name_doesnt_stand_in_for_it(self):
        checkout = TaggedCheckout(self)
        checkout.a_branch_of_its_name_is_at("tagged")
        checkout.tag_names("after")
        self.assert_refuses(checkout.run(), "v1.3.0 was moved to another commit during the build")
        # Nor does it stand in the way.
        checkout.a_branch_of_its_name_is_at("aside")
        checkout.tag_names("tagged")
        result = checkout.run()
        self.assertEqual((result.returncode, result.stderr, len(drafts_made(result))), (0, "", 1))

    def test_a_release_or_draft_of_the_version_that_exists_is_refused(self):
        checkout = TaggedCheckout(self)
        older = [f"v1.2.{number}" for number in range(120, 0, -1)]
        for name, tags in {"a release": ["v1.3.0", "v1.2.0"], "a draft": ["v1.3.0 draft"], "the only one": ["v1.3.0"],
                           "behind many others": [*older, "v1.3.0"]}.items():
            with self.subTest(there_is=name):
                checkout.releases(*tags)
                self.assert_refuses(checkout.run(), "v1.3.0 already exists as a release or draft")

    def test_a_release_with_a_similar_name_is_another_one(self):
        checkout = TaggedCheckout(self)
        for tags in (["v1.3.0-beta"], ["v1.3.01"], [],
                     ["v1.3.0.1 draft", "V1.3.0", "1.3.0", "av1.3.0", "v1x3x0", "v1.3", "v11.3.0"]):
            with self.subTest(tags=tags):
                checkout.releases(*tags)
                result = checkout.run()
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertEqual(len(drafts_made(result)), 1)

    def test_a_second_run_makes_no_second_draft(self):
        checkout = TaggedCheckout(self)
        self.assertEqual(checkout.run().returncode, 0)
        self.assert_refuses(checkout.run(), "v1.3.0 already exists as a release or draft")

    def test_without_githubs_answer_it_stops(self):
        for fails, sentence in {"api": "GitHub didn't say which commit v1.3.0 is",
                                "release list": "GitHub didn't list the releases"}.items():
            with self.subTest(fails=fails):
                checkout = TaggedCheckout(self)
                checkout.answer_as_github(fails=fails)
                result = checkout.run()
                # Above it stands what gh itself said.
                self.assertEqual((result.returncode, result.stderr.splitlines()[-1]), (1, sentence))
                self.assertEqual((result.stdout, drafts_made(result)), ("", []))

        # Nor without the token, which only its own step has.
        result = TaggedCheckout(self).run(given={"GH_TOKEN": None})
        self.assertEqual((result.returncode, result.stdout, drafts_made(result)), (1, "", []))

    def test_a_good_tag_makes_one_draft_with_exactly_the_two_files_and_the_notes(self):
        checkout = TaggedCheckout(self)
        result = checkout.run(cwd=checkout.root / "docs")  # From wherever it's called.
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        (draft,) = drafts_made(result)
        plain, options, words = [], {}, iter(draft)
        for word in words:
            if word in ("--draft", "--verify-tag"):
                options[word] = True
            elif word.startswith("-"):
                options[word] = next(words, None)
            else:
                plain.append(word)
        self.assertEqual(plain[:4], ["gh", "release", "create", "v1.3.0"])
        self.assertEqual(sorted(checkout.root / path for path in plain[4:]), sorted([checkout.image, checkout.latest]))
        options["--notes-file"] = checkout.root / options["--notes-file"]
        # Nothing but these: no flag that publishes, makes a tag, or marks it as the latest.
        self.assertEqual(options, {"--repo": REPOSITORY, "--draft": True, "--verify-tag": True,
                                   "--title": "Tallhorn 1.3.0", "--notes-file": checkout.notes})

        # It's the last thing gh is asked, and the token is in nothing anybody can read.
        self.assertEqual(result.of("gh")[-1], draft)
        for text in (result.stdout, *itertools.chain(*result.calls)):
            self.assertNotIn(TOKEN, text)

    def test_a_draft_github_refuses_isnt_called_ready(self):
        checkout = TaggedCheckout(self)
        checkout.answer_as_github(fails="release create")
        result = checkout.run()
        # Above it stands what gh itself said.
        self.assertEqual((result.returncode, result.stderr.splitlines()[-1]), (1, "GitHub didn't make the draft"))
        self.assertEqual((result.stdout, len(drafts_made(result))), ("", 1))

    def test_wrong_arguments_are_refused(self):
        checkout = TaggedCheckout(self)
        for args in (("",), ("draft",), ("publish",), ("Check",), ("--check",), ("check", "more"), ("v1.3.0",)):
            with self.subTest(args=args):
                result = checkout.run(*args)
                self.assertEqual((result.returncode, result.stdout, result.calls), (64, "", []))
                self.assertRegex(result.stderr, r"^usage: scripts/github-draft\.sh \[check\]\n\Z")


class NothingElse(unittest.TestCase):
    """What the draft's tests rely on: a command that would publish, or change anything else, fails whichever test runs
    it, and the script holds none that no test reaches."""

    def test_a_command_that_changes_anything_else_fails_the_test(self):
        checkout = TaggedCheckout(self)
        for tool, words in (("gh", "release edit v1.3.0 --draft=false"), ("gh", "release upload v1.3.0 x --clobber"),
                            ("gh", "release delete v1.3.0"), ("gh", "api --method POST repos/x/y/git/refs"),
                            ("gh", f"api repos/{REPOSITORY}/commits/v1.3.0 --jq .sha -X PATCH"),
                            ("gh", "workflow run x"), ("git", "tag v1.3.0"), ("git", "config a.b c"), ("curl", "x")):
            with self.subTest(tool=tool, words=words):
                (checkout.records / "unexpected").unlink(missing_ok=True)
                checkout.script.write_text(f"#!/bin/bash\n{tool} {words} || true\n")
                with self.assertRaisesRegex(AssertionError, f"no answer for: {tool} "):
                    checkout.run()

    def test_the_script_names_no_flag_or_command_that_publishes(self):
        writes = re.compile(r"--target|--draft=|--latest|--prerelease|--clobber|--method|\s-X|--input|--(raw-)?field"
                            r"|\brelease\s+(edit|upload|delete)|\bgit\s+(tag|push)\b")
        for line in ("release edit x", "--draft=false", "git tag v1", "api x -X POST"):
            self.assertRegex(line, writes)
        code = [line for line in TaggedCheckout.source.read_text(encoding="utf-8").splitlines()
                if not line.lstrip().startswith("#")]
        self.assertEqual([line for line in code if writes.search(line)], [])


# MARK: - The workflow

WORKFLOW = REPO / ".github/workflows/release.yml"


def read_yaml(text: str):
    """The YAML a workflow is written in: keys under keys, lists, and texts with or without quotes. Anything more is an
    error rather than read wrong (the system's Python reads no YAML)."""
    lines = []  # [indent, text without its comment, the lines of a text that follows ("|")]
    for raw in text.splitlines():
        indent = len(raw) - len(raw.lstrip(" "))
        if lines and lines[-1][2] is not None and (not raw.strip() or indent > lines[-1][0]):
            lines[-1][2].append(raw.strip())
            continue
        bare = re.sub(r"(^|\s)#.*$", "", raw).rstrip()
        if not bare:
            continue
        if "\t" in bare:
            raise ValueError(f"a tab: {raw}")
        follows = bare.endswith(": |")
        lines.append([indent, bare[indent:-2] if follows else bare[indent:], [] if follows else None])
    return _block(lines)


def _block(lines: list):
    indent = lines[0][0]
    starts = [number for number, line in enumerate(lines) if line[0] <= indent] + [len(lines)]
    blocks = [lines[start:end] for start, end in zip(starts, starts[1:])]
    if any(block[0][0] != indent for block in blocks):
        raise ValueError(f"a line further left than its neighbours: {lines}")
    if lines[0][1].startswith("- "):
        return [_item(block) for block in blocks]
    found = {}
    for (_, line, literal), *under in blocks:
        match = re.fullmatch(r"([\w.-]+):(?: +(.+))?", line.rstrip())
        if not match or match[1] in found or (under and (match[2] or literal is not None)):
            raise ValueError(f"not a key of its own: {line}")
        key, value = match.groups()
        if literal is not None:
            found[key] = "\n".join(literal)
        else:
            found[key] = _text(value) if value else _block(under) if under else None
    return found


def _item(block: list):
    (indent, line, literal), *under = block
    if not line.startswith("- "):
        raise ValueError(f"not an item: {line}")
    rest = line[2:].lstrip()
    if re.match(r"[\w.-]+:(\s|$)", rest):
        return _block([[indent + len(line) - len(rest), rest, literal], *under])
    if under:
        raise ValueError(f"an item of more than one line: {line}")
    return _text(rest)


def _text(value: str):
    if value.startswith("[") and value.endswith("]"):
        return [_text(word.strip()) for word in value[1:-1].split(",") if word.strip()]
    quoted = re.fullmatch(r""""([^"\\]*)"|'([^']*)'""", value)
    if quoted:
        return quoted[1] if quoted[1] is not None else quoted[2]
    if value[0] in "&*!|>%@`{}[]\"'" or ": " in value:
        raise ValueError(f"not a plain text: {value}")
    if value in ("true", "false"):
        return value == "true"
    return int(value) if value.isdigit() else value


class Reader(unittest.TestCase):
    """The small YAML reader, which the workflow's rules below rely on."""

    def test_it_reads_what_a_workflow_is_written_in(self):
        self.assertEqual(read_yaml("""\
# A comment.
name: Release # its name
on:
  push:
    tags: ["v*", 'w#1']

  workflow_dispatch:
jobs:
  one:
    steps:
      - uses: a/b@c # v1
        with:
          depth: 0
          keep: false
      - run: |
          first # not a comment
            second

      - name: "a: b"
        if: always()
    needs: [x, y]
  two:
    - plain
"""), {
            "name": "Release", "on": {"push": {"tags": ["v*", "w#1"]}, "workflow_dispatch": None},
            "jobs": {"one": {
                "steps": [{"uses": "a/b@c", "with": {"depth": 0, "keep": False}},
                          {"run": "first # not a comment\nsecond\n"}, {"name": "a: b", "if": "always()"}],
                "needs": ["x", "y"]}, "two": ["plain"]}})

    def test_it_refuses_what_it_would_read_wrong(self):
        for text in ("a: &b c", "a: *b", "a: {b: c}", "a: >\n  b", "a: b\n  c: d", "a: 1\na: 2", "a:\n\tb: c", "a: 'b",
                     "a: \"b # c\"", "a:\n    b: c\n  d: e", "- a\nb: c", "a\nb: c", "<<: x", "a: b: c", "- a\n  b"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                read_yaml(text)


# A secret, however an expression writes it: secrets.X, secrets['X'], toJSON(secrets), secrets: inherit.
SECRET = r"\bsecrets\b"
# GitHub's token, and the variables gh reads it from.
TOKEN_OF_GITHUB = r"\bgithub\s*\.\s*token\b|\bgithub\s*\[|\(\s*github\s*\)|\b(GH|GITHUB)_(ENTERPRISE_)?TOKEN\b"
# What installs a program nobody pinned.
PACKAGE_MANAGER = r"\b(brew|npm|npx|yarn|pip3?|pipx|gem)\b"
CHECK, SETUP, IMPORT, DRAFT, REMOVE = (
    "app/scripts/github-draft.sh check", "app/scripts/bootstrap.sh --ci", "app/scripts/ci-signing.sh import",
    "app/scripts/github-draft.sh", "app/scripts/ci-signing.sh remove")


def texts(value):
    """Every key and every text in a value that was read, however deep."""
    if isinstance(value, dict):
        for key, inner in value.items():
            yield from texts(key)
            yield from texts(inner)
    elif isinstance(value, list):
        for inner in value:
            yield from texts(inner)
    elif value is not None:
        yield str(value)


def names(value, pattern: str) -> bool:
    return any(re.search(pattern, text, re.IGNORECASE) for text in texts(value))


def values(value, key: str):
    """Every value under a key of that name, however deep."""
    if isinstance(value, dict):
        yield from (inner for name, inner in value.items() if name == key)
    for inner in value.values() if isinstance(value, dict) else value if isinstance(value, list) else ():
        yield from values(inner, key)


def steps(workflow: dict) -> list:
    (job,) = workflow["jobs"].values()
    return job["steps"]


def around_the_steps(workflow: dict) -> list:
    """What every step of the job gets or is run by: the workflow's own keys and the job's."""
    (job,) = workflow["jobs"].values()
    return [{key: value for key, value in workflow.items() if key != "jobs"},
            {key: value for key, value in job.items() if key != "steps"}]


def place(workflow: dict, command: str) -> int:
    (found,) = [number for number, step in enumerate(steps(workflow)) if step.get("run") == command]
    return found


class Workflow(unittest.TestCase):
    """.github/workflows/release.yml, rule by rule. Each rule is also asked about copies that break it, so that it can't
    hold by reading nothing. Whether GitHub does what the file says, only a run there shows."""

    def setUp(self):
        self.text = WORKFLOW.read_text(encoding="utf-8")

    def assert_rule(self, rule, *broken) -> None:
        """`broken`: what to replace in the text, and by what, so that the rule no longer holds."""
        self.assertTrue(rule(read_yaml(self.text)))
        for old, new in broken:
            with self.subTest(replaced=old, by=new):
                self.assertEqual(self.text.count(old), 1)
                self.assertFalse(rule(read_yaml(self.text.replace(old, new))))

    def test_it_runs_on_version_tags_only(self):
        def rule(workflow):
            return workflow["on"] == {"push": {"tags": ["v*"]}}

        tags = 'tags: ["v*"]'
        self.assert_rule(rule, (tags, "branches: [main]"), (tags, 'tags: ["*"]'), (tags, 'tags: ["v*", "nightly"]'),
                         (tags, tags + "\n    branches: [main]"), (tags, tags + "\n  pull_request:"),
                         (tags, tags + "\n  pull_request_target:"), (tags, tags + "\n  workflow_dispatch:"),
                         ("  push:\n    " + tags, "  push:"))

    def test_it_names_the_release_environment(self):
        """Its secrets wait for the maintainer's approval (docs/release/ci.md)."""
        def rule(workflow):
            return all(job.get("environment") == "release" for job in workflow["jobs"].values())

        environment = "    environment: release\n"
        self.assert_rule(rule, (environment, ""), (environment, "    environment: test\n"),
                         ("jobs:\n", "jobs:\n  other:\n    steps:\n      - run: env\n"))

    def test_it_may_write_releases_and_nothing_else(self):
        def rule(workflow):
            return list(values(workflow, "permissions")) == [{"contents": "write"}]

        permissions = "permissions:\n  contents: write\n"
        self.assert_rule(rule, (permissions, ""), (permissions, "permissions: write-all\n"),
                         (permissions, permissions + "  id-token: write\n"),
                         (permissions, permissions + "  actions: read\n"),
                         ("    environment: release\n", "    environment: release\n    permissions: write-all\n"))

    def test_every_action_is_pinned_to_a_commit(self):
        def rule(workflow):
            used = list(values(workflow, "uses"))
            return bool(used) and all(re.fullmatch(r"[\w.-]+/[\w./-]+@[0-9a-f]{40}", action) for action in used)

        (pinned,) = re.findall(r"actions/checkout@[0-9a-f]{40}", self.text)
        bootstrap = "      - name: Tools, C libraries and the Xcode project\n"
        self.assert_rule(rule, (pinned, "actions/checkout@v7"), (pinned, "actions/checkout@main"),
                         (pinned, pinned[:-1]), (pinned, "actions/checkout"),
                         (bootstrap, "      - uses: someone/tools@v1\n" + bootstrap),
                         (bootstrap, "      - uses: docker://someone/tools\n" + bootstrap),
                         ("jobs:\n", "jobs:\n  other:\n    uses: someone/x/.github/workflows/y.yml@main\n"))

    def test_no_secret_reaches_a_step_before_the_certificate_import(self):
        """Those steps download and build other people's code."""
        def rule(workflow):
            before = steps(workflow)[:place(workflow, IMPORT)]
            return len(before) > 1 and not names([*around_the_steps(workflow), *before], SECRET)

        setup = "        run: " + SETUP + "\n"
        developer = "      DEVELOPER_DIR: "
        self.assert_rule(
            rule, (setup, setup + "        env:\n          X: ${{ secrets.ASC_KEY_ID }}\n"),
            (setup, setup + "        env:\n          X: ${{ secrets['ASC_KEY_ID'] }}\n"),
            (setup, "        run: echo ${{ toJSON(secrets) }}\n"),
            (setup, "        run: |\n          # ${{ Secrets.ASC_KEY_ID }}\n          true\n"),
            (developer, "      X: ${{ secrets.ASC_KEY_ID }}\n" + developer),
            ("jobs:\n", "env:\n  X: ${{ secrets.ASC_KEY_ID }}\n\njobs:\n"),
            ("          fetch-depth: 0\n", "          fetch-depth: 0\n          ssh-key: ${{ secrets.X }}\n"))

    def test_only_the_draft_step_has_the_github_token(self):
        def rule(workflow):
            draft = steps(workflow)[place(workflow, DRAFT)]
            others = [step for step in steps(workflow) if step is not draft]
            return (draft.get("env") == {"GH_TOKEN": "${{ github.token }}"}
                    and not names([*around_the_steps(workflow), *others], TOKEN_OF_GITHUB))

        key = "          ASC_KEY_ID: ${{ secrets.ASC_KEY_ID }}\n"
        token = "          GH_TOKEN: ${{ github.token }}\n"
        developer = "      DEVELOPER_DIR: "
        self.assert_rule(
            rule, (key, key + token), (key, key + "          X: ${{ github['token'] }}\n"),
            (key, key + "          X: ${{ toJSON(github) }}\n"),
            (key, key + "          X: ${{ secrets.GITHUB_TOKEN }}\n"),
            (developer, "      GH_TOKEN: ${{ github.token }}\n" + developer),
            (token, token + "          X: ${{ secrets.APPLE_TEAM_ID }}\n"), (token, "          GH_TOKEN: none\n"))

    def test_the_checkout_keeps_no_credentials_and_knows_main(self):
        """Kept, the token would lie in the checkout for every later step. And without the whole history, no commit is
        on main."""
        def rule(workflow):
            first = [step.get("with") or {} for step in steps(workflow)
                     if step.get("uses", "").startswith("actions/checkout@")]
            return bool(first) and all(
                given.get("persist-credentials") is False and given.get("fetch-depth") == 0 for given in first)

        credentials, depth = "          persist-credentials: false\n", "          fetch-depth: 0\n"
        self.assert_rule(rule, (credentials, ""), (credentials, "          persist-credentials: true\n"),
                         (depth, ""), (depth, "          fetch-depth: 1\n"))

    def test_the_tag_is_checked_before_anything_is_built(self):
        def rule(workflow):
            first, second, *_ = steps(workflow)
            return first.get("uses", "").startswith("actions/checkout@") and second.get("run") == CHECK

        check = "        run: " + CHECK + "\n"
        setup = "        run: " + SETUP + "\n"
        self.assert_rule(rule, (check, setup), (check, "        run: " + CHECK + " || true\n"),
                         ("      - name: Check the tag", f"      - run: {SETUP}\n\n      - name: Check the tag"))

    def test_the_steps_run_in_order_and_each_stops_at_a_failure(self):
        def rule(workflow):
            ran = [step["run"].split() for step in steps(workflow) if "run" in step]
            return (ran == [CHECK.split(), SETUP.split(), IMPORT.split(), ["make", "dmg"], [DRAFT], REMOVE.split()]
                    and not list(values(workflow, "continue-on-error"))
                    and ["if" in step for step in steps(workflow)] == [False] * 6 + [True])

        check = "        run: " + CHECK + "\n"
        imports = "        run: " + IMPORT + "\n"
        draft = "        run: " + DRAFT + "\n"
        self.assert_rule(rule, (check, check + "        continue-on-error: true\n"),
                         (draft, draft + "        if: always()\n"), (imports, "        run: " + SETUP + "\n"),
                         (draft, draft + "\n      - run: env\n"),
                         ("    environment: release\n", "    environment: release\n    continue-on-error: true\n"))

    def test_it_cleans_up_last_and_also_after_a_failure(self):
        def rule(workflow):
            last = steps(workflow)[-1]
            return last.get("run") == REMOVE and last.get("if") in ("always()", "${{ always() }}")

        always = "        if: always()\n"
        remove = "        run: " + REMOVE + "\n"
        self.assert_rule(rule, (always, ""), (always, "        if: failure()\n"), (always, "        if: success()\n"),
                         (always, "        if: always() && github.ref_name == 'v1'\n"),
                         (remove, "        run: " + REMOVE + " || true\n"),
                         (remove, remove + "\n      - run: echo done\n"))

    def test_it_keeps_no_cache_and_uses_no_other_action(self):
        """What people download is built from the checksum-pinned sources every time."""
        def rule(workflow):
            actions = {action.split("@")[0] for action in values(workflow, "uses")}
            return actions == {"actions/checkout"} and not any(
                names(list((step.get("with") or {}).keys()), "cache") for step in steps(workflow))

        bootstrap, commit = "      - name: Tools, C libraries and the Xcode project\n", "0" * 40
        self.assert_rule(
            rule, (bootstrap, f"      - uses: actions/cache@{commit}\n        with:\n          path: x\n" + bootstrap),
            (bootstrap, f"      - uses: actions/setup-node@{commit}\n" + bootstrap),
            ("          fetch-depth: 0\n", "          fetch-depth: 0\n          cache: npm\n"))

    def test_it_installs_nothing_from_a_package_manager(self):
        """Their packages aren't pinned, and the same Mac later holds the signing certificate. What the setup step runs
        with --ci is in test_bootstrap.py, where it's really run."""
        def rule(workflow):
            commands = list(values(workflow, "run"))
            return SETUP in commands and not names(commands, PACKAGE_MANAGER + r"|\bmake\s+bootstrap\b")

        setup, remove = "        run: " + SETUP + "\n", "        run: " + REMOVE + "\n"
        self.assert_rule(rule, (setup, "        run: make bootstrap\n"),
                         (setup, "        run: app/scripts/bootstrap.sh\n"),
                         (remove, remove + "\n      - run: brew install jq\n"),
                         (remove, remove + "\n      - run: pip3 install x\n"))

        # The C libraries' builds, which the setup starts.
        for name in ("build-cmongo.sh", "build-cssh2.sh"):
            code = [line for line in (SCRIPTS / name).read_text(encoding="utf-8").splitlines()
                    if not line.lstrip().startswith("#")]
            self.assertGreater(len(code), 50)
            self.assertEqual([line for line in code if re.search(PACKAGE_MANAGER, line)], [], name)

    def test_no_command_holds_an_expression(self):
        """GitHub puts an expression's text into the command before a shell reads it, a tag's name with `$(…)` too."""
        def rule(workflow):
            commands = list(values(workflow, "run"))
            return bool(commands) and not names(commands, r"\$\{\{")

        draft = "        run: " + DRAFT + "\n"
        self.assert_rule(rule, (draft, "        run: " + DRAFT + " ${{ github.ref_name }}\n"),
                         (draft, "        run: |\n          echo ${{ github.ref_name }}\n"))

    def test_the_setup_guide_names_every_secret_it_asks_for(self):
        guide = (REPO / "docs/release/ci.md").read_text(encoding="utf-8")
        table = re.findall(r"^\| `(\w+)` \|", guide, re.MULTILINE)
        asked = re.findall(r"^\s+(\w+): \$\{\{ secrets\.(\w+) \}\}$", self.text, re.MULTILINE)
        self.assertEqual(len(asked), len(re.findall(SECRET + r"\.", self.text)))
        for variable, secret in asked:
            self.assertEqual(variable, secret)
        self.assertEqual(sorted(table), sorted(secret for _, secret in asked))
        self.assertGreater(len(table), 5)

    def test_the_setup_guide_protects_version_tags_and_main(self):
        """A tag runs the workflow of the commit it names: whoever may push one could bring a workflow of their own."""
        guide = (REPO / "docs/release/ci.md").read_text(encoding="utf-8")
        (tags,) = re.findall(r"^- \*\*New tag ruleset\*\*.*$", guide, re.MULTILINE)
        for words in ("`v*`", "**Restrict creations**", "**Restrict updates**", "**Restrict deletions**"):
            self.assertIn(words, tags)
        (main,) = re.findall(r"^- \*\*New branch ruleset\*\*.*$", guide, re.MULTILINE)
        self.assertIn("default branch", main)


if __name__ == "__main__":
    unittest.main()
