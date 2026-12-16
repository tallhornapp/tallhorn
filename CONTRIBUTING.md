# Contributing

Thank you for helping. Small fixes can go straight to a pull request. For anything larger, open an issue first, so you don't spend time on something that can't be merged.

## Build and test

```bash
make bootstrap         # once: tools, C libraries, Xcode project
make run               # the app, with sample data
make test              # unit and snapshot tests, no MongoDB needed
make test-integration  # also against real MongoDB servers on your Mac; needs Node.js
make lint
```

`make bootstrap` installs missing tools with Homebrew and turns on the repository's pre-commit hook, which looks for secrets. <!-- claims-check: ignore -->

Snapshot tests compare pictures recorded on the maintainer's Mac. Another macOS version can draw small things differently, so a few may fail for you without a fault in your change. Don't re-record them; say in the pull request which ones failed.

## Rules the code follows

- **Data stays exact.** BSON values never pass through `Double` or `JSONSerialization`.
- **Writes are confirmed.** Every write goes through `ConfirmationPolicy`, and every agent request through `PolicyEngine`.
- **Secrets live in the Keychain**, never in files, logs or exports.
- **Dependencies point one way:** `BisonUI → BisonFeatures → BisonDomain / BisonMCP → BisonDriver → MongoCore`. SuiteKit knows nothing about MongoDB.
- **No new dependency** without agreeing on it in an issue.
- **Text is translated.** Add English to `app/Localizations/en.json`, then run `make strings`.
- **Tests come with the change**, at the lowest level that can catch the bug.

[CLAUDE.md](CLAUDE.md) has the full rules. People and coding agents follow the same ones.

## License of your contribution

What you contribute is licensed under the [Apache License 2.0](LICENSE), like the rest of the code (section 5 of the license). Only send work you have the right to share.
