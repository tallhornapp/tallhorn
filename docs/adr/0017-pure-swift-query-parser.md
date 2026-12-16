# 0017. Parse query text in pure Swift instead of JavaScriptCore

- Status: Accepted
- Date: 2026-09-28
- Related: SPEC QRY-01…03; ARCHITECTURE §5 (`QueryParser`); spike S6; replaces the JSC design assumed for ADR 0011

## Context
The query bar needs mongosh/Compass syntax: unquoted keys, single quotes, comments, trailing commas, `ObjectId(…)`, `ISODate(…)`, `NumberDecimal(…)`, `/regex/i` and Extended JSON wrappers. It must return exact BSON with error positions for the editor. The plan was JavaScriptCore running MongoDB's `shell-bson-parser` bundle (spike S6). That means shipping a JS bundle (a new third-party dependency), a dedicated JS thread with a watchdog, and a round-trip through EJSON text.

## Decision
`BSONCore` gets a pure-Swift parser (`ShellParser`), a tolerant tokenizer for highlighting (`ShellLexer`) and a completion-context helper (`ShellCompletion`). It evaluates no code: only literals and an allowlist of constructors.

Behaviour choices:
- **Numbers.** Integers go to int32, then int64, then double. Literals with `.` or an exponent become doubles, and `123n` is int64. This is deliberately more exact than mongosh.
- **Duplicate keys.** The last value wins, at the first key's position.
- **Generators.** `ObjectId()`, `UUID()` and `new Date()` generate values; the generators are injectable for tests.
- **Dotted unquoted keys** are accepted.
- **Dates** without an offset are UTC.

## Consequences
- No JS dependency and no JS thread.
- Parsing is fast: 1,000 parses of a 300-character filter take 43 ms in a release build.
- Deep nesting is capped at `BSONDocument.maxDepth` and never overflows the stack.
- The v1.0 Script tab (QRY-08) still needs a statement interpreter. A small Swift interpreter for the supported method chains is the default plan, and JavaScriptCore stays an option there.
