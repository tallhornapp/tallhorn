---
name: mcp-tools
description: Rules and workflow for Bison's built-in MCP server (MCPKit + BisonMCP + the bison-mcp helper) — adding or changing a tool (data or app-control), permission levels, PolicyEngine, SafetyValidator, redaction, confirmations, audit, protocol eras (2026-07-28 vs 2025-11-25), transports, and client install snippets. Use for any change under app/Packages/SuiteKit/Sources/MCP*, app/Packages/BisonKit/Sources/BisonMCP, app/Apps/BisonMCPHelper, or any SPEC MCP-* requirement. Security-critical.
---

# MCP in Bison

This is security-critical code: an agent is untrusted input driving a user's databases. Read `docs/SPEC.md` §6 and `docs/ARCHITECTURE.md` §8 before any change. When done, ask the `security-reviewer` subagent to review the diff.

## Invariants (never break these)

1. **Policy lives in the app.** The `bison-mcp` helper is a relay. It only answers `initialize`, `ping`, `server/discover` and static `tools/list` locally, and it never decides access.
2. **Every `tools/call` goes through `PolicyEngine.decide`** before any I/O. There are no shortcuts for "harmless" tools; app-control tools are policy-checked too.
3. **Exactly one audit record per request**, including protocol errors, denials, timeouts and cancellations. Audit rows never contain document bodies or secrets.
4. **Native approval is the authority for writes.** MCP elicitation is at most advisory. It fails closed: anything other than an explicit Allow is a deny.
5. **Redaction runs after the query**, on results and on error strings. A projection can't get around it.
6. **The tool list is identical for every client and sorted by name.** Levels are enforced per call.
7. **Explicit handles, no session state.** `connection` is passed on every call. Cursors are HMAC-sealed handles bound to the principal and parameters.
8. **Untrusted content** is wrapped in `<untrusted-data-{nonce}>`. Credentials, URIs and hostnames are never returned.

## Adding or changing a tool

1. **Spec first.** Add or adjust the row in SPEC §6.4, with the minimum level, what it returns at each level, and its annotations. Get the user's agreement for new tools.
2. **Descriptor** (in `BisonMCP/Tools/<Name>Tool.swift`):
   ```swift
   struct ShowQueryTool: MCPTool {
     static let descriptor = ToolDescriptor(
       name: "show_query",                       // snake_case, ≤ 40 chars, [a-z0-9_]
       title: "Show query in Bison",
       description: "…≤ 2,048 chars; say what the user will see and what the agent gets back…",
       inputSchema: .object([...], required: ["connection", "database", "collection"], additionalProperties: false),
       outputSchema: .object([...]),             // structuredContent ALWAYS conforms, including isError results
       annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false),
       meta: ["anthropic/maxResultSizeChars": 200_000],   // data-returning tools only
       effect: .uiControl,                       // .metadata | .readData | .uiControl | .write | .destructiveWrite
       minimumLevel: .showInApp)
     func call(_ args: JSONValue, context: ToolContext) async throws(ToolFailure) -> ToolOutcome { … }
   }
   ```
3. **Arguments.** Decode into a typed struct with unknown keys rejected. Filters and pipelines are EJSON, converted to `BSONDocument` via MongoCore. Run `SafetyValidator` on every filter, update and pipeline. It is recursive over `$and`/`$or`/`$expr`, `$facet`, and `$lookup`/`$unionWith`/`$graphLookup` sub-pipelines.
4. **Policy.** Register the effect and level. Add rows to `BisonMCPTests/PolicyMatrix.swift` for each level (Blocked, ShowInApp, Read, ReadWrite) × production flag × the relevant safety cases. The matrix test is exhaustive; a missing row fails the build.
5. **Execution.**
   - Use `context.database(for:)`, which returns a scoped `DatabaseClient` with limits applied: `maxTimeMS`, document cap, byte budget.
   - Report progress through `context.progress` for anything over 1 s.
   - Honour cancellation.
   - App-control tools go through `context.workspace` (a `WorkspaceRouter` on the MainActor). They return handles (`tab_id`, `window_id`, `activated`) and summaries, **never documents**.
6. **Result shaping.** Use `context.shape(documents:)` for redaction, truncation, `next_cursor` and untrusted wrapping. Show-in-app counts use `CountBucket`. Errors are `ToolFailure(code:message:)` with codes `denied`, `not_found`, `invalid_argument`, `timeout`, `query_failed`, `user_rejected`, `app_unavailable` or `limit_exceeded`. Messages must be actionable and redacted.
7. **Static manifest.** Regenerate the helper's manifest with `app/scripts/gen-mcp-manifest.sh`. It fails CI if it's stale.
8. **Tests** (see `bison-testing`):
   - Unit: argument decoding, SafetyValidator cases, the policy matrix rows, redaction including `$replaceRoot`, `$project`, `distinct` and errors, shaping budgets.
   - Functional: an in-process pipeline over a real socket against `TestCluster`, with the audit row asserted.
   - E2E: the real helper, each level, approvals (Allow, Deny, timeout, disconnect) where relevant, and app-control assertions via XCUIApplication.
9. **Docs.** Update SPEC §6.4, the client guide in `docs/` (if it exists), and the "Connect a client" snippets if the arguments changed.

## Protocol engine rules (MCPCore)

- The app speaks **2026-07-28 only**:
  - `_meta` `io.modelcontextprotocol/protocolVersion` and `clientCapabilities` are required on every request.
  - Every result carries `resultType`.
  - `ttlMs` and `cacheScope` are included on `tools/list` and `server/discover`.
  - `serverInfo` goes in `_meta`.
- The helper converts legacy clients: it answers `initialize` and `ping`, and stamps modern `_meta` onto forwarded requests.
- **Error codes:**
  - Unknown tool or bad params → JSON-RPC `-32602`.
  - Unknown method → `-32601`.
  - Unsupported version → `-32022`.
  - HTTP header mismatch → `-32020`.
  - Execution problems → `isError: true` results, never JSON-RPC errors.
  - Use app codes ≤ `-33000` only for app-level protocol faults.
- `requestState` and cursor handles are sealed with `RequestStateSealer` (HMAC-SHA256, per-launch key, TTL, single-use nonce).
- **Cancellation:** `notifications/cancelled` → `InFlightRegistry.cancel(id)` → the tool's Task is cancelled → driver cancellation layers (ARCHITECTURE §4.5).

## Transports

- **Unix socket:** BSD `socket(AF_UNIX)` + `DispatchSourceRead`, `SO_NOSIGPIPE`, directory 0700 and socket 0600, path ≤ 104 bytes.
  - Peer check: `LOCAL_PEERTOKEN` → `SecCodeCopyGuestWithAttributes(kSecGuestAttributeAudit)` → `SecCodeCheckValidity(kSecCSStrictValidate)` against the Team-ID requirement, plus an euid check.
  - Not `NWListener`: it gives no peer credentials, and a path overflow silently binds TCP.
- **HTTP (opt-in, v1.0):**
  - Loopback only. POST `/mcp` only.
  - Validate Host and Origin, and require a Bearer token (Keychain; constant-time compare).
  - Validate headers against the body.
  - JSON by default; SSE only for progress or subscriptions.
- The **helper** must never carry `com.apple.security.inherit`. It launches the app by path with `NSWorkspace.openApplication(activates: false)` and `--launched-by-mcp`, then retries the connection for up to 10 s.

## Client facts that shape the design (2026-09)

- Most clients still speak **legacy** over stdio. Claude Code probes 2026-07-28 on stdio only with `MCP_PROTOCOL_NEGOTIATION=auto`.
- Elicitation is missing in Zed and in Claude Desktop's Code tab. That's why native approval is the authority.
- **Codex:**
  - `startup_timeout_sec` is 10 s, so the helper answers discovery from the static manifest.
  - `tool_timeout_sec` is 60 s, so generated configs set it to 180.
  - It ignores `list_changed`.
- **Tool caps:** Cursor about 40 total, Windsurf 100, VS Code 128. Keep Bison at ≤ 20 default tools.
- **Claude Code:** the output cap is 25k tokens unless `anthropic/maxResultSizeChars` is set (≤ 500k chars). Descriptions are truncated at 2,048 chars.
- **Cursor** rejects results that have an `outputSchema` but no `structuredContent`.

## Manual verification

Use the `manual-qa` skill, checklist §I and the "agent adversary" tour. Use `.claude/skills/manual-qa/scripts/mcp.sh` to talk to the helper as a client would.
