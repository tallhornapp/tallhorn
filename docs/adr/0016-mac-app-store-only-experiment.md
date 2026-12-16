# 0016. Sandbox the app, with SSH built in and MCP over localhost HTTP

- Status: Accepted; the Mac App Store channel was ended by 0022. The sandbox, the built-in SSH client and MCP over localhost HTTP stand
- Date: 2026-09-28
- Related: SPEC CONN-16, MCP-10…14, MCP-21; ARCHITECTURE §8, §10; amends ADR 0007

This record is shortened for the public repository: the parts about price and sales are gone, and 0020 replaced them.

## Context
The Mac App Store requires the App Sandbox and doesn't allow a third-party updater. The sandbox:
- blocks the ssh-agent socket and child `ssh` processes;
- makes a sandboxed stdio MCP helper hard to run and to review.

## Decision
- **One sandboxed app.** There is no unsandboxed build.
- **SSH:** a built-in **libssh2** client (CONN-16).
  - libssh2 is linked against the same OpenSSL as libmongoc, wrapped in `SuiteSSH`.
  - Key files and `~/.ssh/config` are read through a security-scoped bookmark, which the user grants once in an open panel.
  - Supported: password, and key file with a passphrase.
  - **Not supported:** ssh-agent (including 1Password and Secretive) and ProxyCommand. The app says so plainly.
- **MCP:** a **localhost HTTP transport only** (MCP-13).
  - It binds to 127.0.0.1 and ::1, needs a bearer token kept in the Keychain, and validates Host and Origin. It uses the `network.server` entitlement.
  - It serves both protocol eras: 2026-07-28, and 2025-11-25 / 2025-06-18 through `LegacySession`.
  - It runs only while the app is running, with agents turned on.
  - The stdio helper, the Unix socket and signature-based peer verification (MCP-10, MCP-11) are deferred.
- **Keep it reversible.** What the sandbox rules out stays behind protocols (`SSHTransport`, `MCPTransport`), and the deferred designs stay in the docs.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|
| An unsandboxed app | ssh-agent, stdio MCP | No App Store, and a wider reach if something goes wrong | The sandbox also protects the user |
| No SSH at first | Fastest | Most production databases sit behind a bastion | Too many people locked out |
| A sandboxed stdio helper beside HTTP | Setup with one `command` line | Review and container prompts unknown | HTTP is proven |

## Consequences
- **Weaker agent identity.** Without the helper there is no code-signature check of the peer. Any local process that holds the token can call the server, and the approval panel shows the name the client gives itself. Mitigations:
  - the token is shown only in the "Connect a Client…" sheet, and can be regenerated;
  - every other layer (levels, confirmations, redaction, audit) is unchanged.
- **Clients need a URL and a token** instead of a command.
- libssh2 is a dependency (C, BSD-3-Clause), listed in the Acknowledgements.
