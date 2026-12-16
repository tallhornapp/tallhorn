# 0020. Make Tallhorn free and open source, with no purchase code

- Status: Accepted; updates: see 0021; the App Store channel: ended by 0022
- Date: 2026-12-15
- Related: SPEC FREE-01; ARCHITECTURE §9, §10

## Context
Version 1.2.0 was free to use, but dashboards and AI agents needed a purchase. With the source public, anyone could build it without the paywall, so the paywall would protect nothing. It also brought a third-party purchase service into an app that otherwise talks to nobody but the user's own servers.

## Decision
- **Free:** every feature works in every build without a purchase, trial, account or licence key (FREE-01).
- **No purchase code:** it is deleted, not switched off. `app/scripts/test_free_app.py` and `test_package_pins.py` fail if any of it comes back.
- **Licence:** the code is under **Apache-2.0**. The licence covers the code; the Tallhorn name and icon are not licensed with it (see [TRADEMARKS.md](../../TRADEMARKS.md)).
- **Agent access doesn't widen by itself:** it stays off on a new install and asks for consent first. Connection levels, redaction, confirmations and the audit log are unchanged.
- **The disk image** is built from this repository and published on GitHub Releases.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| Keep the purchase, publish the source | Possible income | Anyone can build it unlocked | Protects nothing, and costs trust |
| Keep the code, always unlocked | A few lines | A dead paywall in public source | Code to maintain, for nothing |
| GPL or AGPL | Forks must publish their changes | The GPL's terms conflict with the App Store's | An App Store edition should stay possible |
| MIT | Shorter | No patent grant, and nothing said about the name | Apache-2.0 says both |

## Consequences
- Versions already published stay under Apache-2.0.
- This repository starts at the first public version. Earlier development happened in a private repository.
