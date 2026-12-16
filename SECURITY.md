# Reporting a vulnerability

Please don't open a public issue. Use **Security ▸ Report a vulnerability** on this repository: only the maintainer sees it.

Say which version you use, what an attacker could do, and how to reproduce it. Use made-up data, and leave out real passwords, connection strings and documents.

Fixes go into the newest version. Older versions don't get separate fixes.

## What matters most here

- an AI agent doing more than its connection allows, or a write running without the approval it needs
- passwords, keys or redacted fields showing up in logs, files, exports or agent answers
- documents, dashboard files or links that make Tallhorn do something nobody asked for
- changed or lost data: a value whose type or precision isn't kept
