#!/usr/bin/env bash
# Disposable MongoDB environment for manual QA of Bison.
#
#   qa-env.sh up [version]   start a replica set (default 8.0), seed it, print the URI
#   qa-env.sh uri            print the URI of the running QA cluster
#   qa-env.sh seed           (re)seed the running cluster
#   qa-env.sh down           stop the cluster and delete its data
#   qa-env.sh status         show running clusters
#
# Needs Node (npx). Downloads MongoDB server binaries on the first run (cached).
set -euo pipefail

ID="bison-qa"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../../.." && pwd)"
# The same pinned runner as the tests (app/scripts/mongodb-runner/package-lock.json), never an unpinned npx download.
RUNNER=("$ROOT/app/scripts/mongodb-runner.sh")
MONGOSH=(npx -y mongosh@2)

uri() {
  "${RUNNER[@]}" ls 2>/dev/null | sed -n "s/^${ID}: //p" | head -1
}

seed() {
  local u
  u="$(uri)"
  [[ -n "$u" ]] || { echo "QA cluster is not running. Run: $0 up" >&2; exit 1; }
  "${MONGOSH[@]}" "$u" --quiet --file "$HERE/seed.js"
}

case "${1:-}" in
  up)
    version="${2:-8.0}"
    if [[ -n "$(uri)" ]]; then
      echo "QA cluster already running."
    else
      "${RUNNER[@]}" start -t replset --version "$version" --id "$ID" >/dev/null
    fi
    seed
    echo "MONGODB_URI=$(uri)"
    ;;
  uri) uri ;;
  seed) seed ;;
  down) "${RUNNER[@]}" stop --id "$ID" ;;
  status) "${RUNNER[@]}" ls ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
