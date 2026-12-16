---
name: review-localization
description: Use when the user wants to review, audit or improve an existing Bison locale (app/Localizations/<locale>.json and app/Packages/SuiteKit/Localizations/<locale>.json) — naturalness, register, terminology, data-safety wording, length, placeholders — and check it's complete (no keys missing vs en.json, no stale keys). Invoke with a locale code (e.g. "de", "fr", "ja", "zh-Hans", "en"; English is reviewed like any other locale). Grounds every judgment in the per-string spec in references/source-strings.md, never by comparing one locale to another. Triggers: "review the German localization", "audit fr.json", "the Japanese strings sound off", "is the Spanish translation complete".
---

# Review a Bison localization

Deep, reference-driven review of one locale: research every string against its spec, present a digest grouped by severity, discuss with the user, and edit the locale files in the same session.

Bison is a native macOS MongoDB client with an MCP server for AI agents. Audience: developers, DBAs, data engineers. Voice: **neutral-polite and precise, like Xcode and System Settings**; data-safety statements are categorical. See `references/voice-cheatsheet.md`.

## Core principle: the reference is the spec

`references/source-strings.md` holds the per-string spec (meaning, placement, tone, length budget, and for tricky strings intent and register). **It is the source of truth for what each string communicates.**

- `en.json`, `de.json`, `fr.json`, … are all **peer renderings** of that spec. English has no special status during review.
- During review, load only the reference and the target locale's two files. Don't open `en.json` to compare meaning.
- Running the skill on `en` improves English the same way running it on `de` improves German.

The only time `en.json` is read is **seeding**: writing a spec entry for a key that doesn't have one yet.

## Project facts

- A locale is **two files**: `app/Localizations/<locale>.json` (app strings) and `app/Packages/SuiteKit/Localizations/<locale>.json` (shared SuiteKit strings, keys under `suite.`). Review both.
- Keys are nested objects; a leaf is addressed by its dotted path (`databaseOverview.noCollections`). In code a key appears as `String(localized: "<key>", defaultValue: "…")`.
- Each locale mirrors its `en.json` exactly: same keys, same order, no additions, no omissions.
- **Never hand-edit `app/Generated/Localizable.xcstrings`**: it's generated (`make strings`).
- Placeholders are Apple format specifiers: `%@`, `%lld`, `%lf`, positional `%1$@`. They must survive, reordered for grammar if needed. `make strings` refuses to generate if a translation's placeholders don't match English.
- `^[%lld collection](inflect: true)` is automatic grammar agreement (plurals). Keep the wrapper where the language supports inflection.
- `\n` is an intentional line break.

## Process

### 1. Load context

1. `references/voice-cheatsheet.md`
2. `references/quality-dimensions.md`
3. `references/source-strings.md`
4. The target locale's two JSON files.

For deeper product context read `docs/SPEC.md` (requirement rows explain what each screen does) and `CLAUDE.md` (design and data-safety rules).

### 2. Parity check

```sh
python3 - "$LOCALE" <<'PY'
import json, sys
loc = sys.argv[1]
def flat(o, p=""):
    out = {}
    for k, v in o.items():
        key = f"{p}.{k}" if p else k
        out.update(flat(v, key)) if isinstance(v, dict) else out.__setitem__(key, v)
    return out
missing = stale = 0
for base in ("app/Localizations", "app/Packages/SuiteKit/Localizations"):
    en = flat(json.load(open(f"{base}/en.json")))
    try:
        tg = flat(json.load(open(f"{base}/{loc}.json")))
    except FileNotFoundError:
        tg = {}
    m, s = sorted(set(en) - set(tg)), sorted(set(tg) - set(en))
    missing += len(m); stale += len(s)
    for k in m: print("  MISSING", k)
    for k in s: print("  STALE  ", k)
print(f"missing={missing} stale={stale}")
PY
```

Report parity first, as 🔴 Critical:
- **Missing keys** show in English in the app. Default: fill them in this session (they go through seeding and review). If there are hundreds, suggest running the `localize` skill first, then continuing the review.
- **Stale keys** no longer exist in English. Recommend removing them; confirm with the user first.

Don't start the quality review until the user decides how to handle parity.

### 3. Seed missing spec entries (one-time per key)

For every key in the locale without an entry in `references/source-strings.md`:
1. Read its English from `en.json`.
2. Find where it's used: `grep -rn '"<key>"' app/Apps/Bison app/Packages/*/Sources` and read the surrounding view or model to learn the slot (column header, button, menu item, sheet title, error, tooltip, VoiceOver label) and the moment (what the user is doing).
3. Fill in the required fields; add the rich fields only for tricky strings (data safety, destructive confirmations, agent approval, errors, empty states).
4. Append the entry to the matching area section.

With ~1,300 keys, seed lazily: seed only the keys you're reviewing now (one area at a time is fine), not the whole file at once. Announce what you seeded, then stop reading `en.json`.

### 4. Research each string

For every key under review: read its spec, imagine the ideal rendering in the target language (voice guide, glossary in `references/voice-cheatsheet.md`), compare with the current value, score it on the nine dimensions, and assign a severity.

### 5. Present the digest

Group by **severity**, then **area** (the top-level key: `databaseOverview`, `queryBar`, `suite.approvalPanel`, …).

- 🔴 **Critical**: meaning wrong, placeholder broken, data-safety claim weakened, destructive action mislabeled, overflow that breaks the UI.
- 🟡 **Quality**: naturalness, register, terminology, consistency.
- 🟢 **Polish**: minor wording.

```
KEY: databaseOverview.statsUnavailable
DIMENSION(S): naturalness, consistency
CURRENT:   "<current value>"
SUGGESTED: "<better value>"
WHY: one sentence grounded in the spec and voice guide.
```

Group three or more items with the same critique into one block.

### 6. Discuss and edit incrementally

Wait for decisions ("accept all in queryBar", "skip this", "give me two alternatives"). Apply each decision right away with the Edit tool — don't batch to the end. Keep valid JSON, 2-space indent, the same key order as `en.json`. Never rename, add or remove keys outside the parity pass.

After edits: validate both files parse, then `make strings` and `make strings-check` (fix any placeholder error it reports).

### 7. Wrap up

Summarize changes per severity and area, confirm parity is `missing=0 stale=0` (or what was deferred), list anything you weren't sure about for a native reviewer, and mention that `references/source-strings.md` grew if you seeded entries. Don't commit unless the user asks.

## What this skill does not do

- Compare locales with each other.
- Read `en.json` outside seeding.
- Apply edits without the user's per-item or per-group decision.
- Edit the generated catalog.
- Review more than one locale per session.

## Common mistakes

- Opening `en.json` to "check the meaning" — use the spec.
- Softening a data-safety or permission statement ("Agents can only read on this connection" must stay categorical).
- Translating MongoDB syntax, BSON type names, field paths or product names.
- Using English Title Case in languages that don't use it.
- Leaving two renderings of one concept in the same locale (e.g. two words for "collection").
