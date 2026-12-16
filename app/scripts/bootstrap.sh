#!/usr/bin/env bash
# One-time (idempotent) setup for a fresh clone: tools, the vendored C binaries, and the Xcode project.
#
#   scripts/bootstrap.sh        on your Mac: Homebrew installs the tools that are missing
#   scripts/bootstrap.sh --ci   on a GitHub Mac: nothing comes from Homebrew, because its packages aren't pinned and the
#                               release run later holds the signing certificate. GitHub's image has the tools the build
#                               needs but XcodeGen, which is downloaded in the version whose checksum is below.
set -euo pipefail
ci=""
case "$#:${1:-}" in
  0:) ;;
  1:--ci) ci=1 ;;
  *) echo "usage: scripts/bootstrap.sh [--ci]" >&2; exit 64 ;;
esac
APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$APP"

# The checksum GitHub publishes for this release's xcodegen.zip. Change both together.
xcodegen_version=2.49.0
xcodegen_sha256=ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53

if [[ -n "$ci" ]]; then
  for tool in cmake pkg-config; do
    command -v "$tool" >/dev/null || { echo "this Mac has no $tool, and --ci installs nothing with Homebrew" >&2; exit 1; }
  done
  tools="$APP/build/tools"
  rm -rf "$tools" && mkdir -p "$tools"
  curl -fsSL --retry 3 -o "$tools/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$xcodegen_version/xcodegen.zip"
  if ! shasum -a 256 -c - >/dev/null 2>&1 <<<"$xcodegen_sha256  $tools/xcodegen.zip"; then
    echo "the XcodeGen $xcodegen_version download doesn't have the expected checksum" >&2
    exit 1
  fi
  ditto -x -k "$tools/xcodegen.zip" "$tools"
  export PATH="$tools/xcodegen/bin:$PATH"
  # For the steps after this one.
  if [[ -n "${GITHUB_PATH:-}" ]]; then echo "$tools/xcodegen/bin" >> "$GITHUB_PATH"; fi
else
  need() { command -v "$1" >/dev/null || { echo "installing $1…"; brew install "$2"; }; }
  command -v brew >/dev/null || { echo "Homebrew is required: https://brew.sh"; exit 1; }
  need xcodegen xcodegen
  need xcbeautify xcbeautify
  need pkg-config pkg-config
  need cmake cmake
  need node node     # npx runs mongodb-runner for integration tests and QA
  need gitleaks gitleaks   # the pre-commit hook scans staged changes for secrets
fi
xcrun swift-format --version >/dev/null 2>&1 || { echo "Xcode 26.4+ with swift-format is required"; exit 1; }

git config core.hooksPath .githooks   # .githooks/pre-commit keeps keys and passwords out of commits

if [[ ! -d Vendor/CMongo.xcframework || ! -d Vendor/COpenSSL.xcframework ]]; then
  echo "Building COpenSSL + CMongo xcframeworks (OpenSSL, libmongoc, zstd; ~10–20 min the first time)…"
  scripts/build-cmongo.sh
fi
if [[ ! -d Vendor/CSSH2.xcframework ]]; then
  echo "Building CSSH2.xcframework (libssh2 against the same OpenSSL; ~1 min)…"
  scripts/build-cssh2.sh
fi

xcodegen generate --spec project.yml
echo "Ready. Try: app/scripts/test.sh unit"
