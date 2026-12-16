#!/usr/bin/env python3
"""Minimal MCP stdio client for manual QA of Bison's `bison-mcp` helper.

Usage:
  mcp_client.py HELPER tools
  mcp_client.py HELPER call TOOL '{"json":"args"}'
  mcp_client.py HELPER modern METHOD '{"json":"params"}'
  mcp_client.py HELPER raw < requests.jsonl

Speaks the legacy (initialize-based) protocol for `tools`/`call`, which is what most
shipping clients use, and the 2026-07-28 stateless protocol for `modern`. It prints every
message received (responses, progress and other notifications) as pretty JSON. It waits
for each request's response by id, so writes waiting on approval in Bison are fine.
"""
import json
import subprocess
import sys
import threading
import queue

TIMEOUT_S = 180  # longer than Bison's 120 s approval timeout
CLIENT = {"name": "bison-qa", "version": "0"}


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    helper, mode, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
    proc = subprocess.Popen([helper], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=sys.stderr, text=True, bufsize=1)
    inbox: "queue.Queue[dict]" = queue.Queue()

    def reader() -> None:
        for line in proc.stdout:  # type: ignore[union-attr]
            line = line.strip()
            if not line:
                continue
            try:
                inbox.put(json.loads(line))
            except ValueError:
                print(f"!! non-JSON line from helper: {line}", file=sys.stderr)
        inbox.put({"__eof__": True})

    threading.Thread(target=reader, daemon=True).start()

    def send(msg: dict) -> None:
        proc.stdin.write(json.dumps(msg) + "\n")  # type: ignore[union-attr]
        proc.stdin.flush()  # type: ignore[union-attr]

    def request(msg: dict) -> dict:
        send(msg)
        while True:
            try:
                got = inbox.get(timeout=TIMEOUT_S)
            except queue.Empty:
                raise SystemExit(f"timeout waiting for response to id {msg['id']}")
            if got.get("__eof__"):
                raise SystemExit("helper exited before responding")
            print(json.dumps(got, indent=2, ensure_ascii=False))
            if got.get("id") == msg["id"] and ("result" in got or "error" in got):
                return got

    def legacy_init() -> None:
        request({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": CLIENT}})
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    if mode == "tools":
        legacy_init()
        request({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    elif mode == "call":
        tool = rest[0]
        args = json.loads(rest[1]) if len(rest) > 1 else {}
        legacy_init()
        request({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                 "params": {"name": tool, "arguments": args}})
    elif mode == "modern":
        method = rest[0]
        params = json.loads(rest[1]) if len(rest) > 1 else {}
        params.setdefault("_meta", {}).update({
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {},
            "io.modelcontextprotocol/clientInfo": CLIENT,
        })
        request({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
    elif mode == "raw":
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            if "id" in msg:
                request(msg)
            else:
                send(msg)
    else:
        print(__doc__)
        return 2

    proc.stdin.close()  # type: ignore[union-attr]
    proc.wait(timeout=10)
    return 0


if __name__ == "__main__":
    sys.exit(main())
