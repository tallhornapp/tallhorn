#!/usr/bin/env bash
# PostToolUse hook: format Swift files Claude just wrote or edited, using the repo's .swift-format.
# Never blocks the edit: every failure path exits 0 silently.
set -uo pipefail
input="$(cat)"
file="$(printf '%s' "$input" | /usr/bin/python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("tool_input",{}).get("file_path",""))
except Exception: print("")' 2>/dev/null)"
[[ "$file" == *.swift && -f "$file" ]] || exit 0
root="${CLAUDE_PROJECT_DIR:-$(pwd)}"
config="$root/app/.swift-format"
[[ -f "$config" ]] || exit 0
case "$file" in "$root"/app/Vendor/*|"$root"/app/build/*|*/Generated/*|*/.build/*) exit 0 ;; esac
xcrun swift-format format --in-place --configuration "$config" "$file" >/dev/null 2>&1 || true
exit 0
