#!/usr/bin/env bash
# Reports which SPEC requirement IDs have tests tagged `.spec("ID")` (Swift Testing) or `// spec: ID` (XCTest UI
# tests), and fails if an MVP requirement has none (ARCHITECTURE §12). IDs, their areas and their tags all come from
# SPEC.md: a requirement is MVP when its Tag column starts with M ("M", "M/1", "M (internal) / 1 (UI)").
#
# Usage: scripts/spec-coverage.sh [SPEC.md [test directory…]]   (default: docs/SPEC.md, app/Packages and app/Apps)
set -euo pipefail
export LC_ALL=C
APP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC="${1:-$(dirname "$APP")/docs/SPEC.md}"
if (($# > 1)); then DIRS=("${@:2}"); else DIRS=("$APP/Packages" "$APP/Apps"); fi

# One "ID<tab>Tag" line per requirement row. The tag is the last cell of tables whose header ends in Tag (so a `\|` in
# the text can't shift it); tables without one (the NFRs) give an empty tag.
rows=$(awk -F'|' '
  /^\|[[:space:]]*ID[[:space:]]*\|/ { tagged = ($(NF - 1) ~ /^[[:space:]]*Tag[[:space:]]*$/); next }
  /^\|[[:space:]]*[A-Z]+-[0-9]+[[:space:]]*\|/ {
    id = $2; gsub(/[[:space:]]/, "", id)
    tag = tagged ? $(NF - 1) : ""; gsub(/^[[:space:]]+|[[:space:]]+$/, "", tag)
    print id "\t" tag
  }' "$SPEC")
all_ids=$(cut -f1 <<<"$rows" | sort -u)
required=$(awk -F'\t' '$2 ~ /^M([[:space:]\/(]|$)/ { print $1 }' <<<"$rows" | sort -u)

# Swift sources only, outside SwiftPM's .build directories. TEST-n IDs are the trait's own test fixtures.
search=(grep -rhoE --include='*.swift' --exclude-dir=.build)
tested=$( ("${search[@]}" '\.spec\(("[A-Z]+-[0-9]+"(, *)?)+\)' "${DIRS[@]}" 2>/dev/null | grep -oE '[A-Z]+-[0-9]+' || true
  "${search[@]}" '// spec: [A-Z]+-[0-9]+( *, *[A-Z]+-[0-9]+)*' "${DIRS[@]}" 2>/dev/null | grep -oE '[A-Z]+-[0-9]+' \
    || true) | { grep -v '^TEST-' || true; } | sort -u)

covered=$(comm -12 <(echo "$all_ids") <(echo "$tested") | grep -c . || true)
echo "SPEC requirements with tests: $covered / $(grep -c . <<<"$all_ids")"
missing=0
while read -r id; do
  [[ -n "$id" ]] || continue
  if ! grep -qx "$id" <<<"$tested"; then echo "  MISSING tests for MVP requirement $id"; missing=1; fi
done <<<"$required"
unknown=$(comm -13 <(echo "$all_ids") <(echo "$tested") | tr '\n' ' ')
[[ -z "${unknown// /}" ]] || echo "  note: tests reference IDs not in SPEC.md: $unknown"
exit $missing
