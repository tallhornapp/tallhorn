<p align="center">
  <img src="docs/images/tallhorn-icon.png" alt="Tallhorn icon: an Alpine ibex" width="112">
</p>

<h1 align="center">Tallhorn: open-source MongoDB® client for Mac</h1>

<p align="center">
  Browse and edit your data, write queries and pipelines, and see why a query is slow, in an app built with SwiftUI and AppKit.<br>
  A built-in MCP server lets AI agents work with your databases, with the access you set for each connection.
</p>

<p align="center">
  <a href="https://tallhorn.app">Website</a> ·
  <a href="https://github.com/tallhornapp/tallhorn/releases/latest">Download</a> ·
  <a href="https://tallhorn.app/features/">Features</a> ·
  <a href="https://github.com/tallhornapp/tallhorn/issues">Report a bug</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/tallhorn-mongodb-documents-dark.webp">
  <img src="docs/images/tallhorn-mongodb-documents-light.webp" alt="Tallhorn window with a MongoDB collection shown as a table, and databases in the sidebar">
</picture>

<sub>Every screenshot shows made-up sample data.</sub>

## Download and install

1. Download `Tallhorn.dmg` from the [latest release](https://github.com/tallhornapp/tallhorn/releases/latest).
2. Open it and drag Tallhorn to your Applications folder.

The app is signed with a Developer ID and notarized by Apple. It's free, every feature is included, and there is no account. Tallhorn asks once whether it may check for new versions, and contacts nobody about them until you say yes. To update, download the new version and replace the app.

## What it does

- **[Documents](https://tallhorn.app/features/document-browser/)** as a table, a tree or JSON, with filters, sorts and projections that complete your field names.
- **[Exact editing](https://tallhorn.app/features/document-editor/).** Int64, Decimal128, dates and key order stay as they are. You review a diff, and only the fields you changed are written.
- **[Queries and JavaScript](https://tallhorn.app/features/query-builder/)** with a mongosh-style `db`, a console and saved queries.
- **[Aggregation](https://tallhorn.app/features/aggregation/)** one stage at a time, with a preview of what each stage returns.
- **[Explain plans and indexes](https://tallhorn.app/features/indexes-explain/)** in plain language: the index used, the keys and documents examined, the time per stage.
- **[Dashboards](https://tallhorn.app/features/dashboards/)** saved as plain files you can share through git.
- **[Connections](https://tallhorn.app/features/connections/)** to local servers, replica sets and Atlas, also over SSH, TLS and client certificates. Production is marked red and confirms every write.
- **[Export](https://tallhorn.app/features/data-export/)** to JSON, NDJSON or CSV.

<table>
  <tr>
    <td width="50%"><img src="docs/images/tallhorn-aggregation-pipeline.webp" alt="Aggregation pipeline in Tallhorn, with a preview of the documents one stage returns"></td>
    <td width="50%"><img src="docs/images/tallhorn-explain-plan.webp" alt="Explain plan in Tallhorn: the index used and the keys and documents examined"></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/tallhorn-query-builder-javascript.webp" alt="JavaScript query in Tallhorn's Query Builder with its results in a table"></td>
    <td width="50%"><img src="docs/images/tallhorn-mongodb-dashboard.webp" alt="Dashboard in Tallhorn with charts, a number and a table built from MongoDB queries"></td>
  </tr>
</table>

## Let AI agents query your databases

Claude Code, Claude Desktop, Cursor, GitHub Copilot in VS Code, Codex and other MCP clients connect to a server that runs inside Tallhorn, on your Mac only. It is off until you turn it on.

Each connection starts as **Blocked**. You can open it to **Show in App**, **Read** or **Read-Write**, and limit it to some databases. By default every write waits for your approval, fields you choose are redacted, and every request is logged. [How agent access works](https://tallhorn.app/features/ai-agents/).

<img src="docs/images/tallhorn-ai-agent-approval.webp" alt="Tallhorn asking for approval before an AI agent's write runs" width="420">

## Coming from Robo 3T, Compass or Studio 3T

The website compares Tallhorn with [Robo 3T](https://tallhorn.app/compare/robo-3t/), [MongoDB Compass](https://tallhorn.app/compare/mongodb-compass/), [Studio 3T](https://tallhorn.app/compare/studio-3t/) and [others](https://tallhorn.app/compare/), and says where each of them does more.

## Requirements

- macOS 15 or later, on Apple silicon or Intel
- MongoDB 4.4 or later, on your own server or Atlas

## Privacy and security

Passwords and SSH passphrases stay in the macOS Keychain. There are no analytics and no tracking, and your database data goes nowhere but your Mac and your servers. An agent you allow to read sends what it reads to its own provider. Found a vulnerability? Please [report it privately](SECURITY.md).

## Build it from source

You need Xcode 26.4 or later and [Homebrew](https://brew.sh) for the build tools. <!-- claims-check: ignore -->
No Apple developer account is needed for a Debug build.

```bash
git clone https://github.com/tallhornapp/tallhorn.git
cd tallhorn
make bootstrap   # installs the tools, builds the C libraries, generates the Xcode project
make run         # opens Tallhorn with a sample catalog and its own empty data folder
```

The first `make bootstrap` takes 10 to 20 minutes: it builds OpenSSL, libmongoc and libssh2 from checksum-pinned sources. [CONTRIBUTING.md](CONTRIBUTING.md) covers the tests.

## How it's built

Swift 6 with strict concurrency. SwiftUI draws the windows and forms; AppKit draws the grid, the tree and the code editor. MongoDB's own C driver, libmongoc, sits behind a Swift wrapper and runs on its own threads. The BSON code is pure Swift.

```
app/Packages/SuiteKit    grid, tree, code editor, storage, Keychain, SSH, MCP server
app/Packages/MongoKit    BSON, and the wrapper over libmongoc
app/Packages/BisonKit    the app itself: domain, driver, agent tools, features, views
docs/                    requirements, architecture and decisions
```

Modules and targets carry the old name: the app is Tallhorn (formerly Bison). Start with [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), then [docs/SPEC.md](docs/SPEC.md) for what each feature must do.

## Contributing

Bug reports and fixes are welcome. Please open an issue before a large change. [CONTRIBUTING.md](CONTRIBUTING.md) has the details.

## License and trademarks

The code is under the [Apache License 2.0](LICENSE). The Tallhorn name and icon are not part of that license: see [TRADEMARKS.md](TRADEMARKS.md).

MongoDB is a registered trademark of MongoDB, Inc. Tallhorn is not affiliated with or endorsed by MongoDB, Inc. <!-- claims-check: ignore -->
