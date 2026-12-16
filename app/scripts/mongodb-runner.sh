#!/usr/bin/env bash
# Runs the pinned mongodb-runner: test.sh, MongoTestSupport's TestCluster and the manual-QA environment all start
# MongoDB through this, never through an unpinned `npx` download. scripts/mongodb-runner/package-lock.json fixes the
# version and integrity hash of every package; `npm ci` installs exactly that into build/mongodb-runner the first time
# and again whenever the lockfile changes. Install scripts are disabled (none of these packages needs one).
#
# Usage: scripts/mongodb-runner.sh <mongodb-runner arguments>   e.g. `ls`, `start -t replset --version 8.0 --id x`
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PINS="$SCRIPTS/mongodb-runner"
PREFIX="$(dirname "$SCRIPTS")/build/mongodb-runner"
BIN="$PREFIX/node_modules/.bin/mongodb-runner"

installed() { [[ -x "$BIN" ]] && cmp -s "$PINS/package-lock.json" "$PREFIX/installed-package-lock.json"; }

install() {
  command -v npm >/dev/null || { echo "mongodb-runner: npm not found; install Node.js (brew install node)" >&2; exit 1; }
  mkdir -p "$(dirname "$PREFIX")"
  # Test processes can start together on a fresh checkout: one installs while the others wait for it.
  local lock="$PREFIX.lock" waited=0
  until mkdir "$lock" 2>/dev/null; do
    ((waited++ < 600)) || { echo "mongodb-runner: $lock is stale (an install was interrupted); remove it" >&2; exit 1; }
    sleep 1
  done
  trap 'rmdir "$lock"' EXIT
  if ! installed; then
    rm -rf "$PREFIX"
    mkdir -p "$PREFIX"
    cp "$PINS/package.json" "$PINS/package-lock.json" "$PREFIX/"
    npm ci --prefix "$PREFIX" --ignore-scripts --no-audit --no-fund --loglevel=error >&2
    cp "$PINS/package-lock.json" "$PREFIX/installed-package-lock.json"
  fi
  rmdir "$lock"
  trap - EXIT
}

installed || install
# The runner keeps its cluster list in ~/.mongodb/runner2 and `ls` fails (ENOENT) until something has created it, as on a
# fresh CI machine.
mkdir -p ~/.mongodb/runner2
exec "$BIN" "$@"
