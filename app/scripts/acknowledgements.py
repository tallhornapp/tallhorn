#!/usr/bin/env python3
"""Generates the Acknowledgements shown in Bison from the licences of everything that ships.

Shipped third-party code: the vendored C libraries (app/Vendor/*-licenses, written by the build-* scripts) and the
Swift packages linked into the app (GRDB). Test-only packages (snapshot testing and its dependencies) don't ship and
aren't listed.

Run after bumping a vendored library or a package: app/scripts/acknowledgements.py
Output: app/Packages/BisonKit/Sources/BisonUI/Resources/Acknowledgements.json (checked in).
"""
import json
import pathlib
import re
import sys

APP = pathlib.Path(__file__).resolve().parent.parent
VENDOR = APP / "Vendor"
OUTPUT = APP / "Packages/BisonKit/Sources/BisonUI/Resources/Acknowledgements.json"
# The package versions the app ships: the generated project's Package.resolved, tracked in git, which test.sh and
# release.sh build with (-onlyUsePackageVersionsFromResolvedFile).
RESOLVED = APP / "Bison.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

# (name, licence, licence file, version source)
C_LIBRARIES = [
    ("libmongoc and libbson", "Apache License 2.0", "CMongo-licenses/libmongoc-COPYING.txt", "libmongoc"),
    ("libmongoc third-party notices", "Various (see text)", "CMongo-licenses/libmongoc-THIRD_PARTY_NOTICES.txt", None),
    ("libbson third-party notices", "Various (see text)", "CMongo-licenses/libbson-THIRD_PARTY_NOTICES.txt", None),
    ("utf8proc", "MIT License", "CMongo-licenses/utf8proc-LICENSE.md", "utf8proc"),
    ("zlib", "zlib License", "CMongo-licenses/zlib-LICENSE.txt", "zlib"),
    ("Zstandard", "BSD License", "CMongo-licenses/zstd-LICENSE.txt", "zstd"),
    ("OpenSSL", "Apache License 2.0", "COpenSSL-licenses/OpenSSL-LICENSE.txt", "openssl"),
    ("libssh2", "BSD 3-Clause License", "CSSH2-licenses/libssh2-COPYING.txt", "libssh2"),
]

SWIFT_PACKAGES = [("GRDB.swift", "MIT License", "GRDB.swift")]


def versions() -> dict[str, str]:
    found: dict[str, str] = {}
    for path in VENDOR.glob("*-licenses/VERSIONS.txt"):
        for line in path.read_text().splitlines():
            parts = line.split()
            if len(parts) >= 2:
                found[parts[0].lower()] = parts[1]
    return found


def pinned_version(name: str, resolved: pathlib.Path = RESOLVED) -> str:
    """The version of the package `name` (e.g. GRDB.swift) that the app build pins."""
    if not resolved.exists():
        sys.exit(f"missing {resolved}; it is tracked in git, restore it")
    for pin in json.loads(resolved.read_text()).get("pins", []):
        location = pin.get("location", "").rstrip("/").removesuffix(".git").lower()
        if pin.get("identity", "").lower() == name.lower() or location.endswith("/" + name.lower()):
            version = pin.get("state", {}).get("version", "")
            if version:
                return version
    sys.exit(f"{name} has no version pin in {resolved}")


def licence_file(name: str) -> pathlib.Path:
    """The package's licence from the app build's checkout (derived data), else from a package build's."""
    for pattern in (f"build/dd/SourcePackages/checkouts/{name}/LICENSE*", f"Packages/*/.build/checkouts/{name}/LICENSE*"):
        for path in sorted(APP.glob(pattern)):
            return path
    sys.exit(f"{name}: no checkout with a LICENSE; build the app or the packages first")


def package_version(name: str) -> tuple[str, pathlib.Path]:
    return pinned_version(name), licence_file(name)


def main() -> None:
    known = versions()
    entries = []
    for name, licence, file, version_key in C_LIBRARIES:
        path = VENDOR / file
        if not path.exists():
            sys.exit(f"missing {path}; run the build-* scripts or bootstrap.sh")
        version = ""
        if version_key:
            version = next((v for k, v in known.items() if k.startswith(version_key)), "")
        entries.append({"name": name, "version": version, "license": licence, "text": path.read_text().strip()})
    for name, licence, checkout in SWIFT_PACKAGES:
        version, path = package_version(checkout)
        entries.append({"name": name, "version": version, "license": licence, "text": path.read_text().strip()})
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_text(json.dumps(entries, indent=2, ensure_ascii=False) + "\n")
    print(f"wrote {len(entries)} entries to {OUTPUT.relative_to(APP)}")


if __name__ == "__main__":
    main()
