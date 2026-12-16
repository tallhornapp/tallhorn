# 0022. Distribute Tallhorn only as a direct download

- Status: Accepted
- Date: 2026-12-16
- Related: SPEC UPD-03; ARCHITECTURE §10; ADR 0021; ends the App Store channel of ADR 0016 and ADR 0020

## Context
- ADR 0020 kept two channels: the Mac App Store, and a notarized disk image on GitHub Releases.
- Two channels mean two signings, two sets of rules, a store listing to keep up and a review before every release, for one free app.

## Decision
- **One channel:** `Tallhorn.dmg`, signed with Developer ID and notarized, on GitHub Releases.
- **The App Store build goes**, with its export options and scripts. A build from source still has no update check (UPD-03).
- **The app stays sandboxed.** That was the store's rule, but it also limits what a hostile document or agent could reach.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| Both channels (ADR 0020) | Found in store search; the store updates its copies | Everything twice, and a review before each release | One is enough for a free app |
| Drop the sandbox too | ssh-agent, ProxyCommand and a stdio MCP server could work | Widens what an attack could reach | Its own decision, if people ask for it |

## Consequences
- Apple documents crash reports for developers only for TestFlight and App Store copies. Expect none from the download: a crash is known when someone reports it.
- Everyone updates by hand (ADR 0021), so a security fix needs a clear announcement.
