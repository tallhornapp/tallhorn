# 0021. Tell people about a new version, and never install it

- Status: Accepted
- Date: 2026-12-15
- Related: SPEC UPD-01, UPD-02, UPD-03; ARCHITECTURE §9, §10.1; replaces the "updates through Sparkle" part of ADR 0020

## Context
- Tallhorn is also a notarized disk image on GitHub Releases (ADR 0020). Nothing updates a copy downloaded that way, so its owner would never hear of a fix.
- ADR 0020 planned Sparkle for it. In a sandboxed app, Sparkle needs two exceptions from the sandbox and an installer service, and its sandboxed setup had a high-severity flaw until 2.11.0 (2026-12-13). Its signing key must never be lost: without it, no copy in use can be updated again.
- The app makes no web request: it connects only to the person's own servers.

## Decision
- **A notice, not an updater.** The downloaded app can ask for the newest version number, says when there is a newer one, and opens the download page. It downloads and installs nothing.
- **Nothing before a yes.** The app asks once, on its second launch, in a strip and never a pop-up. Until someone agrees or chooses Check for Updates…, it makes no request.
- **The request says nothing about the person.** It is one GET of `https://tallhorn.app/latest.json` with three fixed headers: no version, no macOS, no language, no cookie. The answer is two version numbers. The app shows only those and opens only its own fixed address, so whoever controls the file can't put a text or a link in the app.
- **The address decides.** `release.sh dmg` writes it into Info.plist. A build from source has none, and then there is no menu command, no setting, no question and no request. `release.sh` stops if the download lacks the exact address.
- **Both addresses are on tallhorn.app** and forward to GitHub, so the releases can move without stranding copies already in use.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| Sparkle in a second app target | Updates install themselves; nobody stays behind for long | Two sandbox exceptions, a key that must never be lost, a dependency that replaces the app, a second target to test | Too much to carry and to trust, for a free app kept by one person |
| Sparkle in the same target, switched on at release | One target | The same, and the build people get is never the one tested daily | Same |
| No check at all | Nothing to build, no request ever | People never hear of a security fix | Worse for them than one question |
| Ask GitHub's API directly | No website in between | Ties every copy ever downloaded to one host and its limits; the answer is large and full of text | The address has to outlive the host |

## Consequences
- People replace the app by hand, so some stay on old versions, security fixes included. A Homebrew cask could help later.
- `latest.json` isn't signed. Whoever controls the domain or the GitHub organization could announce a version that doesn't exist. They could replace the download too, so both accounts need two-factor sign-in.
- The file names one version. Once the newest one needs a newer macOS, people on an older macOS don't hear of a later fix for theirs.
- The question names Cloudflare and GitHub, which see the person's IP address. Moving to another host makes that untrue in old copies, so a new version with a new text has to come first.
- The two addresses have to work for as long as anyone uses a copy.
- Revisit if many people stay on old versions after a security fix.
