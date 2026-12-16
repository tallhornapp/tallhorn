# Releases on GitHub

Pushing the tag `v<version>` builds Tallhorn on a GitHub Mac, signs it, has Apple notarize it, and puts `Tallhorn.dmg` and `latest.json` in a **draft** release. Nobody sees the draft until you publish it.

## Set it up once

Needs the repository to be public: on the free plan, GitHub offers the approval step only there.

### 1. The environment

**Settings ▸ Environments ▸ New environment**, named `release`:

- **Required reviewers:** yourself. Leave **Prevent self-review** off, or you can't approve your own release.
- **Allow administrators to bypass configured protection rules:** off.
- **Deployment branches and tags ▸ Selected branches and tags ▸ Add rule ▸ Tag:** `v*`.

### 2. The secrets

Add each one in the `release` environment, under **Environment secrets**, not under the repository's own secrets. GitHub hides their values in the build log.

| Secret | Where it comes from |
|---|---|
| `APPLE_TEAM_ID` | developer.apple.com ▸ Account ▸ Membership details ▸ Team ID |
| `DEVELOPER_ID_P12_BASE64` | Keychain Access ▸ My Certificates ▸ **Developer ID Application** ▸ Export, as a `.p12` with a long random password. Then `base64 -i <file>.p12 \| pbcopy` |
| `DEVELOPER_ID_P12_PASSWORD` | the password you just gave that file |
| `DEVELOPER_ID_PROFILE_BASE64` | developer.apple.com ▸ Profiles ▸ **+** ▸ **Developer ID** ▸ the app's identifier (`app.tallhorn`) ▸ the same certificate. Download it, then `base64 -i <file>.provisionprofile \| pbcopy` |
| `ASC_KEY_P8_BASE64` | App Store Connect ▸ Users and Access ▸ Integrations ▸ App Store Connect API ▸ **Team Keys** ▸ **+**, role **Developer**. It downloads once. Then `base64 -i <file>.p8 \| pbcopy` |
| `ASC_KEY_ID` | the Key ID beside that key |
| `ASC_ISSUER_ID` | the Issuer ID above the list of keys |

Afterwards delete the three files from your Mac, or keep them in a password manager. Never put them in this folder.

### 3. Protect the tags and `main`

A tag runs the workflow **as it is in the tagged commit**. Someone who can push a tag could therefore bring a workflow of their own, and your approval would hand it the secrets. So only you may make or move a version tag.

**Settings ▸ Rules ▸ Rulesets ▸ New ruleset:**

- **New tag ruleset**, target `v*`: turn on **Restrict creations**, **Restrict updates** and **Restrict deletions**. In the bypass list: **Repository admin**, nobody else.
- **New branch ruleset**, target the default branch: turn on **Restrict deletions**, **Block force pushes** and **Require a pull request before merging**. In the bypass list: **Repository admin**, nobody else.

Set both to **Active**.

### 4. Protect released files

**Settings ▸ General ▸ Releases ▸ Enable release immutability.** Once published, a release's files can't be swapped.

## Make a release

1. `make bump part=minor` (or `patch`), and write `docs/release/notes/<version>.md`.
2. Commit both to `main` and push.
3. `git tag v<version>` and `git push origin v<version>`.
4. GitHub asks you to approve the run: **Actions ▸ the run ▸ Review deployments**. Approve only a run you just started yourself, for a commit that is on `main`. If you didn't push that tag, reject it.
5. When it's done, open the draft under **Releases**. Download the disk image, install it and try it.
6. **Publish release.** From then on, the website's download button and the app's check find it.

If a run fails, nothing is published. Fix the cause on `main`, delete the tag (`git push origin :v<version>`) and push it again.

## When something expires

- The Developer ID certificate runs until January 2028. Renew it and the profile together, then replace those three secrets. Copies already released keep working.
- **Never revoke the certificate** unless its key was stolen: that can stop released copies from opening.
- If a key leaks, revoke the App Store Connect key first. It takes effect at once, and only notarization needs it.
