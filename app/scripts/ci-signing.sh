#!/usr/bin/env bash
# The signing certificate, its profile and the notarization key on a GitHub Mac, for one run of
# .github/workflows/release.yml. docs/release/ci.md says where each secret comes from.
#
#   scripts/ci-signing.sh import   from the environment: DEVELOPER_ID_P12_BASE64, DEVELOPER_ID_P12_PASSWORD,
#                                  DEVELOPER_ID_PROFILE_BASE64, ASC_KEY_P8_BASE64 and APPLE_TEAM_ID. It hands
#                                  DIRECT_PROFILE_SPECIFIER and ASC_KEY_PATH to the steps after it.
#   scripts/ci-signing.sh remove   deletes all of it; run it after a failure too. Fine when there is nothing.
#
# It prints no secret. It changes the keychains of the Mac it runs on, so it refuses to run anywhere else.
set -euo pipefail
umask 077

mode="${1:-}"
[[ $# -eq 1 && ( "$mode" == "import" || "$mode" == "remove" ) ]] || { echo "usage: scripts/ci-signing.sh import | remove" >&2; exit 64; }
if [[ "${GITHUB_ACTIONS:-}" != "true" || -z "${RUNNER_TEMP:-}" ]]; then
  echo "ci-signing.sh only runs on GitHub Actions: it would change this Mac's keychains" >&2
  exit 1
fi
cd "$(dirname "$0")/.."

work="$RUNNER_TEMP/tallhorn-signing"
keychain="$work/signing.keychain-db"
key="$work/AuthKey.p8"
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
team_file="config/Team.local.xcconfig"

if [[ "$mode" == "remove" ]]; then
  [[ ! -f "$keychain" ]] || security delete-keychain "$keychain" || true
  if [[ -s "$work/installed-profile" ]]; then rm -f "$(cat "$work/installed-profile")"; fi
  rm -rf "$work"
  rm -f "$team_file"
  echo "✓ The certificate, the profile, the key and the team file are gone"
  exit 0
fi

stop() { echo "$1" >&2; exit 1; }
for name in DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD DEVELOPER_ID_PROFILE_BASE64 ASC_KEY_P8_BASE64 APPLE_TEAM_ID; do
  [[ -n "${!name:-}" ]] || stop "the secret $name is missing from the environment \"release\""
done
# The whole value, not one line of it: grep -x is content with one.
whole() { local LC_ALL=C; [[ "$1" =~ ^$2$ ]]; }
# A paste into GitHub's form can leave a line break at the end.
APPLE_TEAM_ID="${APPLE_TEAM_ID%$'\n'}"
whole "$APPLE_TEAM_ID" '[A-Z0-9]{10}' || stop "APPLE_TEAM_ID isn't ten capital letters and digits"
mkdir -p "$work" "$profiles"

decode() { base64 --decode <<<"${!1}" > "$2" 2>/dev/null && [[ -s "$2" ]] || stop "$1 isn't base64"; }
decode DEVELOPER_ID_P12_BASE64 "$work/certificate.p12"
decode DEVELOPER_ID_PROFILE_BASE64 "$work/direct.provisionprofile"
decode ASC_KEY_P8_BASE64 "$key"

# A keychain of its own, with a password nobody knows. Only codesign and security may use the key in it (no -A).
# That doesn't stop a program running as this user from copying it: what does is that nothing unpinned runs on this Mac
# (bootstrap.sh --ci). "-x", not extractable, was tried on macOS 27, and the key could still be exported.
password=$(openssl rand -hex 32)
echo "::add-mask::$password"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 14400 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/certificate.p12" -k "$keychain" -f pkcs12 -P "$DEVELOPER_ID_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security >/dev/null || stop "the certificate doesn't open with its password"
rm -f "$work/certificate.p12"
# Without this, macOS asks in a window whether codesign may use the key. Its output names the certificate.
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null 2>&1 \
  || stop "the certificate has no private key"
others=()
while IFS= read -r line; do others+=("$line"); done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/')
security list-keychains -d user -s "$keychain" ${others[@]+"${others[@]}"}

# Xcode finds a profile by its UUID, which is also what the build is told.
in_profile() { security cms -D -i "$work/direct.provisionprofile" 2>/dev/null | plutil -extract "$1" raw -o - - 2>/dev/null; }
uuid=$(in_profile UUID) || uuid=""
whole "$uuid" '[0-9A-Fa-f-]{36}' || stop "DEVELOPER_ID_PROFILE_BASE64 isn't a provisioning profile"
# Xcode would refuse another app's profile too, but only after the libraries are built.
app_id=$(in_profile 'Entitlements.com\.apple\.application-identifier') || app_id=""
[[ "$app_id" == "$APPLE_TEAM_ID.app.tallhorn" ]] \
  || stop "DEVELOPER_ID_PROFILE_BASE64 is a profile for another app or team, not for app.tallhorn"
echo "$profiles/$uuid.provisionprofile" > "$work/installed-profile"
mv "$work/direct.provisionprofile" "$profiles/$uuid.provisionprofile"

printf 'DEVELOPMENT_TEAM = %s\n' "$APPLE_TEAM_ID" > "$team_file"
{
  echo "DIRECT_PROFILE_SPECIFIER=$uuid"
  echo "ASC_KEY_PATH=$key"
} >> "$GITHUB_ENV"
echo "✓ The certificate, the profile, the key and the team file are in place"
