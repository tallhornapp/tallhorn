#!/usr/bin/env python3
"""Enforce Bison's line-coverage gate.

Usage:
  scripts/coverage-check.py build/PackageTests.xcresult [build/UITests.xcresult ...] [--lcov build/UITests.lcov ...]
  scripts/coverage-check.py --json report.json          # a saved `xccov view --report --json` (tests of this script)

How coverage is measured
- Xcode attributes a statically linked module's lines to whichever bundle links it (SuiteCore's code shows up
  under "SuiteCoreTests"), so files are grouped by *source path*: Packages/<Pkg>/Sources/<Module>/… → Module,
  Apps/<Target>/… → Target.
- Line data is unioned across every bundle (`xccov view --archive`) and every LCOV file. LCOV comes from the
  UI-test run, captured directly with LLVM profiles because Xcode's per-process capture for the app is flaky.
- Files outside app/ (dependencies), test sources and the reasoned exclusions in scripts/coverage.json are ignored.

Thresholds come from scripts/coverage.json. Exit code: 0 pass, 1 fail, 2 usage/config error.
"""
from __future__ import annotations

import fnmatch
import json
import os
import subprocess
import sys
import re
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / "scripts" / "coverage.json"

Lines = dict[int, bool]  # line number → covered?


def rel(path: str) -> str:
    try:
        return str(Path(path).resolve().relative_to(ROOT))
    except ValueError:
        return path


def module_of(path: str) -> str:
    """Packages/<Pkg>/Sources/<Module>/… → Module; Apps/<Target>/… → Target."""
    parts = path.split("/")
    if parts[0] == "Apps" and len(parts) > 1:
        return parts[1]
    if "Sources" in parts:
        i = parts.index("Sources")
        if i + 1 < len(parts) - 1:
            return parts[i + 1]
    return parts[0]


def matches(value: str, rules: list[dict]) -> bool:
    return any(fnmatch.fnmatch(value, r["pattern"]) for r in rules)


def merge(into: dict[str, Lines], path: str, lines: Lines) -> None:
    target = into.setdefault(path, {})
    for number, covered in lines.items():
        target[number] = target.get(number, False) or covered


def xcresult_lines(bundles: list[str]) -> dict[str, Lines]:
    bundle = bundles[0]
    if len(bundles) > 1:
        bundle = os.path.join(tempfile.mkdtemp(), "Merged.xcresult")
        subprocess.run(["xcrun", "xcresulttool", "merge", *bundles, "--output-path", bundle],
                       check=True, stdout=subprocess.DEVNULL)
    listing = subprocess.run(["xcrun", "xccov", "view", "--archive", "--file-list", bundle],
                             capture_output=True, text=True)
    result: dict[str, Lines] = {}
    for path in listing.stdout.splitlines():
        out = subprocess.run(["xcrun", "xccov", "view", "--archive", "--file", path, bundle],
                             capture_output=True, text=True)
        if out.returncode != 0:
            continue
        lines: Lines = {}
        for line in out.stdout.splitlines():  # "  12: 3" executable (hit 3×) · "  13: *" not executable
            head, sep, rest = line.partition(":")
            count = rest.strip().split(" ")[0] if sep else ""
            if head.strip().isdigit() and count not in ("", "*"):
                lines[int(head)] = count.isdigit() and int(count) > 0
        merge(result, rel(path), lines)
    return result


def lcov_lines(paths: list[str]) -> dict[str, Lines]:
    result: dict[str, Lines] = {}
    for lcov in paths:
        current: str | None = None
        for line in Path(lcov).read_text().splitlines():
            if line.startswith("SF:"):
                current = rel(line[3:])
            elif line.startswith("DA:") and current:
                number, hits = line[3:].split(",")[:2]
                merge(result, current, {int(number): int(hits) > 0})
            elif line == "end_of_record":
                current = None
    return result


def report_lines(report_path: str) -> dict[str, Lines]:
    """--json mode: only per-file counts are available, so synthesize line maps (best copy per file)."""
    report = json.loads(Path(report_path).read_text())
    best: dict[str, tuple[int, int]] = {}
    for target in report.get("targets", []):
        for f in target.get("files", []):
            c, e = f["coveredLines"], f["executableLines"]
            path = rel(f["path"])
            if e and (path not in best or c / e > best[path][0] / best[path][1]):
                best[path] = (c, e)
    return {p: {i: i < c for i in range(e)} for p, (c, e) in best.items()}


# Which Swift has executable lines, as `swiftc -profile-coverage-mapping` reports them:
# - bodies: functions, initializers, deinit, subscripts, accessors, observers, computed properties and closures;
# - initializers of instance stored properties (`var count = 0`, `lazy var`, even `= nil`) in a struct, class or actor;
# - in a static or global initializer, only the closures the compiler makes: `&&`, `||` and `??` operands, and
#   functions passed as values (`map(\.name)`, `map(Int.init)`, `sorted(by: <)`).
# A file of only protocols, enums of cases, type aliases or plain static and global constants
# (`static let shared = Store()`) has none, so LLVM leaves it out of the report and that absence is fine.
# Known blind spot: an unapplied method passed as a value (`map(Type.method)`) in a file with no other code.

TYPE_KEYWORDS = {"class", "struct", "enum", "protocol", "extension", "actor"}
INSTANCE_STORAGE = {"class", "struct", "actor"}  # the types that can have stored instance properties

# The last of these before a `{` names what the brace opens: a type body holds declarations, anything else is code.
DECLARATION = re.compile(
    r"(?<![\w.$])(class|struct|enum|protocol|extension|actor|func|init|deinit|subscript|var|let|case|typealias"
    r"|associatedtype|import|macro|operator|precedencegroup)\b"
)
PROPERTY = re.compile(r"(?<![\w.$])(let|var)\b")
STATIC = re.compile(r"\b(static|class)\b")
INITIALIZER = re.compile(r"(?<![=!<>])=(?![=>])")
ATTRIBUTE = re.compile(r"@[\w.]+(?:\s*\([^()]*\))?")

# `{ get }`, `{ get set }`, `{ get async throws }`: protocol requirements declare accessors without bodies.
_ACCESSOR = r"(?:(?:mutating|nonmutating)\s+)?(?:get|set)(?:\s+async)?(?:\s+throws(?:\s*\([^()]*\))?)?"
REQUIREMENT = re.compile(r"\{\s*" + _ACCESSOR + r"(?:\s+" + _ACCESSOR + r")?\s*\}")

# Closures the compiler makes inside an otherwise plain static or global initializer.
COMPILER_CLOSURES = re.compile(
    r"&&|\|\||\?\?"  # autoclosure operands
    r"|[(,:]\s*[-+*/%<>=!&|^~]+\s*[),\]]"  # an operator passed as a function: sorted(by: <), reduce(0, +)
    r"|\.init\b(?!\s*\()|\.init\s*\((?:\s*\w+:)+\s*\)"  # an initializer passed as a function: map(Int.init)
    r"|[(,:]\s*\\\."  # a key path passed as a function: map(\.name)
)


def _skip_parentheses(source: str, start: int) -> int:
    """The index just past the `)` matching the `(` at `start` (string interpolation), skipping nested literals."""
    depth, i = 0, start
    while i < len(source):
        if source[i] in "\"#":
            end = _literal_end(source, i)
            if end is not None:
                i = end
                continue
        depth += {"(": 1, ")": -1}.get(source[i], 0)
        i += 1
        if depth == 0:
            return i
    return i


def _literal_end(source: str, start: int) -> int | None:
    """The index just past the string or `#/…/#` regex literal opening at `start`, or None if none opens there."""
    i = start
    while i < len(source) and source[i] == "#":
        i += 1
    hashes = i - start
    if hashes and source.startswith("/", i):  # extended regex literal
        end = source.find("/" + "#" * hashes, i + 1)
        return len(source) if end < 0 else end + 1 + hashes
    if not source.startswith('"', i):
        return None
    triple = source.startswith('"""', i)
    close = ('"""' if triple else '"') + "#" * hashes
    escape = "\\" + "#" * hashes
    i += 3 if triple else 1
    while i < len(source):
        if source.startswith(escape, i):
            i += len(escape)
            if source.startswith("(", i):
                i = _skip_parentheses(source, i)
            else:
                i += 1
            continue
        if source.startswith(close, i):
            return i + len(close)
        if not triple and source[i] == "\n":
            return i  # unterminated: stop at the line end, as the compiler does
        i += 1
    return len(source)


def _block_comment_end(source: str, start: int) -> int:
    """Swift block comments nest."""
    depth, i = 0, start
    while i < len(source):
        if source.startswith("/*", i):
            depth, i = depth + 1, i + 2
        elif source.startswith("*/", i):
            depth, i = depth - 1, i + 2
            if depth == 0:
                return i
        else:
            i += 1
    return i


def _bare_regex_end(source: str, start: int, previous: str) -> int | None:
    """`/…/` where an expression can start (after `=`, `(`, `,`, …) and not followed by a space: a regex literal."""
    if previous not in "=(,:[!&|?{;" or start + 1 >= len(source) or source[start + 1] in " \t\n/*=)":
        return None
    i = start + 1
    while i < len(source) and source[i] != "\n":
        if source[i] == "\\":
            i += 2
            continue
        if source[i] == "/":
            return i + 1
        i += 1
    return None


def swift_code(source: str) -> str:
    """The source with comments and string and regex literals blanked (line breaks kept): only code is left."""
    out: list[str] = []
    previous = ";"  # the last code character, where a line break counts as a statement start
    i = 0
    while i < len(source):
        end, literal = None, False
        if source.startswith("//", i):
            end = source.find("\n", i)
            end = len(source) if end < 0 else end
        elif source.startswith("/*", i):
            end = _block_comment_end(source, i)
        elif source[i] in "\"#":
            end, literal = _literal_end(source, i), True
        elif source[i] == "/":
            end, literal = _bare_regex_end(source, i, previous), True
        if end is None:
            out.append(source[i])
            if source[i] not in " \t":
                previous = ";" if source[i] == "\n" else source[i]
            i += 1
        else:
            out.append(" " + "\n" * source.count("\n", i, end))
            previous = '"' if literal else previous  # a literal is an operand: a `/` after it divides
            i = end
    return "".join(out)


def _initializer_is_code(region: str, container: str) -> bool:
    """Whether a property declared in `region` (declarations directly inside `container`) has a measured initializer."""
    properties = list(PROPERTY.finditer(region))
    for match in properties:
        declaration = region[match.end() :]
        following = DECLARATION.search(declaration)
        declaration = declaration[: following.start()] if following else declaration
        initializer = INITIALIZER.search(declaration)
        if not initializer:
            continue
        line_start = region.rfind("\n", 0, match.start()) + 1
        is_static = STATIC.search(region[line_start : match.start()]) is not None
        if container in INSTANCE_STORAGE and not is_static:
            return True
        if COMPILER_CLOSURES.search(declaration[initializer.end() :]):
            return True
    return False


def has_executable_code(path: Path) -> bool:
    code = REQUIREMENT.sub(" ", ATTRIBUTE.sub(" ", swift_code(path.read_text(errors="replace"))))
    containers: list[str] = []  # the type bodies around the current position ("file" at the top level)
    start = 0
    for brace in re.finditer(r"[{};]", code):
        region = code[start : brace.start()]
        start = brace.end()
        if _initializer_is_code(region, containers[-1] if containers else "file"):
            return True
        if brace.group() == "{":
            keywords = DECLARATION.findall(region)
            if not keywords or keywords[-1] not in TYPE_KEYWORDS:
                return True  # a body or a closure
            containers.append(keywords[-1])
        elif brace.group() == "}" and containers:
            containers.pop()
    return _initializer_is_code(code[start:], containers[-1] if containers else "file")


def source_universe(scope: str, cfg: dict) -> list[str]:
    """Every production Swift file that should show up in the coverage data (MCP-free, relative to app/)."""
    roots = ["Packages/*/Sources/**/*.swift"]
    if scope == "all":
        roots.append("Apps/**/*.swift")
    files: list[str] = []
    for pattern in roots:
        for path in sorted(ROOT.glob(pattern)):
            relative = str(path.relative_to(ROOT))
            if "/.build/" in relative or matches(relative, cfg["excludeFiles"]):
                continue
            if matches(module_of(relative), cfg["excludeModules"]):
                continue
            files.append(relative)
    return files


def main(argv: list[str]) -> int:
    if not argv:
        print(__doc__)
        return 2
    cfg = json.loads(CONFIG.read_text())
    for rule in cfg["excludeModules"] + cfg["excludeFiles"]:
        if not rule.get("reason"):
            print(f"coverage.json: exclusion {rule['pattern']!r} has no reason", file=sys.stderr)
            return 2
    th = cfg["threshold"]

    # --universe all (default): every package and app source must be accounted for. packages: package sources only
    # (a SwiftPM-only run can't measure app targets). none: don't reconcile (the --json self-test mode's default).
    scope = "all"
    explicit_scope = "--universe" in argv
    if explicit_scope:
        i = argv.index("--universe")
        if i + 1 >= len(argv) or argv[i + 1] not in ("all", "packages", "none"):
            print("--universe takes all, packages or none", file=sys.stderr)
            return 2
        scope = argv[i + 1]
        argv = argv[:i] + argv[i + 2 :]

    if argv[:1] == ["--json"]:
        if len(argv) < 2:
            print(__doc__)
            return 2
        files = report_lines(argv[1])
        scope = scope if explicit_scope else "none"
    else:
        bundles = [a for a in argv if a.endswith(".xcresult")]
        lcovs = [argv[i + 1] for i, a in enumerate(argv) if a == "--lcov" and i + 1 < len(argv)]
        if not bundles and not lcovs:
            print(__doc__)
            return 2
        # A requested input that isn't there is an error, never silently skipped: the gate would otherwise pass on
        # whatever remains.
        missing = [p for p in bundles + lcovs if not Path(p).exists()]
        if missing:
            for path in missing:
                print(f"coverage input not found: {path}", file=sys.stderr)
            return 2
        files = xcresult_lines(bundles) if bundles else {}
        for path, lines in lcov_lines(lcovs).items():
            merge(files, path, lines)

    per_file: dict[str, tuple[int, int]] = {}
    for path, lines in files.items():
        # Outside app/ or under build/ (SwiftPM checkouts, derived data) = dependencies, never ours to cover.
        if not lines or path.startswith(("/", "build/")) or matches(path, cfg["excludeFiles"]):
            continue
        if matches(module_of(path), cfg["excludeModules"]):
            continue
        per_file[path] = (sum(lines.values()), len(lines))

    modules: dict[str, list[int]] = {}
    for path, (c, e) in per_file.items():
        acc = modules.setdefault(module_of(path), [0, 0])
        acc[0] += c
        acc[1] += e

    failures: list[str] = []
    total_c = sum(c for c, _ in per_file.values())
    total_e = sum(e for _, e in per_file.values())
    # Nothing measured is a failure, never 100%: missing instrumentation must not look like full coverage.
    if total_e == 0:
        print("Coverage gate FAILED: the inputs contain no measured lines.")
        return 1
    overall = 100.0 * total_c / total_e
    if scope != "none":
        for path in source_universe(scope, cfg):
            if path not in per_file and has_executable_code(ROOT / path):
                failures.append(f"file {path}: no coverage data (not built into any measured test)")

    print(f"{'Module':<36}{'Lines':>16}{'Coverage':>10}")
    for name, (c, e) in sorted(modules.items()):
        pct = 100.0 * c / e
        flag = "" if pct >= th["perModule"] else "  ✗"
        print(f"{name:<36}{f'{c}/{e}':>16}{pct:>9.2f}%{flag}")
        if pct < th["perModule"]:
            failures.append(f"module {name}: {pct:.2f}% < {th['perModule']}%")
    print(f"{'OVERALL':<36}{f'{total_c}/{total_e}':>16}{overall:>9.2f}%")
    if overall < th["overall"]:
        failures.append(f"overall: {overall:.2f}% < {th['overall']}%")
    for path, (c, e) in sorted(per_file.items(), key=lambda kv: kv[1][0] / kv[1][1]):
        if 100.0 * c / e < th["perFile"]:
            failures.append(f"file {path}: {100.0 * c / e:.1f}% < {th['perFile']}% ({e - c} lines uncovered)")

    if failures:
        print("\nCoverage gate FAILED:")
        for f in failures:
            print(f"  - {f}")
        return 1
    print("\nCoverage gate passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
