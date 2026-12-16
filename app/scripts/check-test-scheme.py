#!/usr/bin/env python3
"""Fails when a package test target is missing from the BisonPackageTests scheme in project.yml.

`test.sh unit|integration|all` (and so CI) runs package tests only through that scheme, so a `.testTarget` left out
of it never runs and its code silently loses coverage.

Usage: scripts/check-test-scheme.py [app directory]   (default: the app/ this script lives in)
Exit code: 0 when every test target is in the scheme, 1 otherwise.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

PACKAGES = ("SuiteKit", "MongoKit", "BisonKit")
SCHEME = "BisonPackageTests"

TEST_TARGET = re.compile(r'\.testTarget\(\s*name:\s*"([^"]+)"')


def test_targets(manifest: str) -> list[str]:
    """The `.testTarget(name: …)` names in a Package.swift (commented-out lines don't count)."""
    code = "\n".join(line.split("//", 1)[0] for line in manifest.splitlines())
    return TEST_TARGET.findall(code)


def scheme_test_targets(project_yml: str, scheme: str = SCHEME) -> set[str]:
    """`package: Package/Target` entries under schemes.<scheme>.test.targets."""
    found: set[str] = set()
    path: list[tuple[int, str]] = []  # (indent, key) of the mapping keys enclosing the current line
    for raw in project_yml.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        while path and path[-1][0] >= indent:
            path.pop()
        keys = [key for _, key in path]
        entry = re.match(r"\s*-\s*package:\s*(\S+)\s*$", line)
        if entry and keys == ["schemes", scheme, "test", "targets"]:
            found.add(entry.group(1))
            continue
        key = re.match(r"\s*([\w.-]+):", line)
        if key and not line.lstrip().startswith("-"):
            path.append((indent, key.group(1)))
    return found


def missing_targets(app: Path) -> list[str]:
    listed = scheme_test_targets((app / "project.yml").read_text())
    missing = []
    for package in PACKAGES:
        for target in test_targets((app / "Packages" / package / "Package.swift").read_text()):
            if f"{package}/{target}" not in listed:
                missing.append(f"{package}/{target}")
    return missing


def main(argv: list[str]) -> int:
    app = Path(argv[0]) if argv else Path(__file__).resolve().parent.parent
    missing = missing_targets(app)
    for target in missing:
        print(f"error: test target {target} is not in project.yml's {SCHEME} scheme, so it never runs in "
              f"test.sh or CI; add `- package: {target}` under schemes.{SCHEME}.test.targets")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
