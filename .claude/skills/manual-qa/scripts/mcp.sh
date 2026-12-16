#!/usr/bin/env bash
# Talk to Bison's MCP helper over stdio the way an agent would.
#
#   mcp.sh tools                              list tools (legacy initialize handshake)
#   mcp.sh call <tool> '<json-arguments>'     call one tool and print every message received
#   mcp.sh modern <method> '<json-params>'    send one 2026-07-28 stateless request
#   mcp.sh raw < requests.jsonl               send your own JSON-RPC lines
#
# Env: BISON_MCP (default: the helper inside the most recent Debug build of Tallhorn.app).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
HELPER="${BISON_MCP:-$(find "$REPO/app/build" "$HOME/Library/Developer/Xcode/DerivedData" \
  -path '*Build/Products/Debug/Tallhorn.app/Contents/MacOS/bison-mcp' -type f -print0 2>/dev/null \
  | xargs -0 ls -t 2>/dev/null | head -1)}"
[[ -x "${HELPER:-}" ]] || { echo "bison-mcp not found; build the app or set BISON_MCP" >&2; exit 1; }

[[ $# -ge 1 ]] || { sed -n '2,9p' "$0"; exit 2; }
exec python3 "$HERE/mcp_client.py" "$HELPER" "$@"
