#!/usr/bin/env python3
"""Talk to Tallhorn's agent server (the localhost HTTP transport, the only one the shipping build has) the way an
agent would.

    mcp_http.py tools                          tools/list (2026-07-28 stateless request)
    mcp_http.py call <tool> '<json-arguments>' one tools/call; prints isError, the text and the structured result
    mcp_http.py raw <method> '<json-params>'   any method

Env: QA_AGENTS_PORT and QA_AGENTS_TOKEN, the values the Debug app was launched with
(ui.sh launch … --fresh --env BISON_QA_AGENTS_PORT=<port> --env BISON_QA_AGENTS_TOKEN=<32+ characters>).
QA_CLIENT names the client (default "QA agent"). Every exchange is appended to $QA_OUT/mcp-transcript.jsonl
(default qa-reports/current); the token is never written there.
"""

import datetime
import http.client
import json
import os
import sys
import time
from pathlib import Path


def request(method: str, params: dict = None, timeout: float = 200) -> dict:
    port = int(os.environ["QA_AGENTS_PORT"])
    token = os.environ["QA_AGENTS_TOKEN"]
    meta = {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": os.environ.get("QA_CLIENT", "QA agent"), "version": "1"},
    }
    params = dict(params or {})
    params["_meta"] = meta
    body = {"jsonrpc": "2.0", "id": time.time_ns() // 1000, "method": method, "params": params}
    headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
    started = time.monotonic()
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    connection.request("POST", "/mcp", json.dumps(body), headers)
    response = connection.getresponse()
    raw = response.read().decode()
    result = {"http_status": response.status, "elapsed_seconds": round(time.monotonic() - started, 3)}
    try:
        result["body"] = json.loads(raw)
    except ValueError:
        result["raw"] = raw
    connection.close()
    out = Path(os.environ.get("QA_OUT", "qa-reports/current"))
    out.mkdir(parents=True, exist_ok=True)
    with (out / "mcp-transcript.jsonl").open("a") as log:
        stamp = datetime.datetime.now(datetime.timezone.utc).isoformat()
        log.write(json.dumps({"time": stamp, "request": body, "response": result}) + "\n")
    return result


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in ("tools", "call", "raw"):
        print(__doc__.strip())
        return 2
    mode = sys.argv[1]
    if mode == "tools":
        reply = request("tools/list")
        print([tool["name"] for tool in reply.get("body", {}).get("result", {}).get("tools", [])])
        return 0
    if mode == "call":
        arguments = json.loads(sys.argv[3] if len(sys.argv) > 3 else "{}")
        reply = request("tools/call", {"name": sys.argv[2], "arguments": arguments})
    else:
        reply = request(sys.argv[2], json.loads(sys.argv[3] if len(sys.argv) > 3 else "{}"))
    result = (reply.get("body") or {}).get("result")
    if result is None:
        print(json.dumps(reply, indent=1, ensure_ascii=False)[:6000])
        return 0
    shown = {
        "isError": result.get("isError", False),
        "text": [c.get("text") for c in result.get("content", []) if c.get("type") == "text"],
        "structured": result.get("structuredContent"),
    }
    print(json.dumps(shown, indent=1, ensure_ascii=False)[:6000])
    return 0


if __name__ == "__main__":
    sys.exit(main())
