# Third-party skills vendored into this repo

Every file below was read in full and reviewed for safety and accuracy before vendoring on 2026-09-28. No prompt-injection, exfiltration, network or install behaviour was found beyond what's noted. Each vendored `SKILL.md` starts with a **"Bison overrides"** section that corrects stack- and SDK-specific issues, and those overrides take precedence.

| Skill dir | Upstream | Commit | License | Bison modifications |
|---|---|---|---|---|
| `swiftui-expert-skill/` | https://github.com/AvdLee/SwiftUI-Agent-Skill | b24e68a | MIT (© Antoine van der Lee), `LICENSE` kept | Removed `references/iphone-duo.md`, `references/document-apps.md`, `agents/`, `assets/`. `${SKILL_DIR}` → `.claude/skills/swiftui-expert-skill`. Trimmed the description. Added overrides. |
| `swift-concurrency/` | https://github.com/AvdLee/Swift-Concurrency-Agent-Skill | d577081 | MIT, `LICENSE` kept | Removed `references/async-algorithms.md`, `references/core-data.md`, `agents/`, `assets/`, and marked references to them. Added overrides. |
| `swift-testing-expert/` | https://github.com/AvdLee/Swift-Testing-Agent-Skill | 798e9b1 | MIT, `LICENSE` kept | Added overrides. |
| `appkit-accessibility-auditor/`, `swiftui-accessibility-auditor/` | https://github.com/rgmez/apple-accessibility-skills | ab6f678 | MIT, `LICENSE` kept | Fixed the checklist artifact path. Added overrides. |
| `compose-app-icon/` | https://github.com/giginet/apple-icon-composer-skill | eb6051e | Apache-2.0, `LICENSE` kept | **Modified files:** `SKILL.md` (scripts path, overrides section). Removed `scripts/tests/`. Scripts are otherwise unchanged. `uv sync` fetches `jsonschema` from PyPI (pinned in `uv.lock`). |

Plugins enabled for the project (`.claude/settings.json`):
- `swift-lsp@claude-plugins-official` (Anthropic, Apache-2.0). SourceKit-LSP code intelligence, using `/usr/bin/sourcekit-lsp` from Xcode.

## Updating

Re-clone upstream at a new commit into a scratch directory and diff it against the vendored copy. Re-read every changed file for safety, then re-apply the modifications listed above and update this table. Never pull upstream changes without reviewing them.
