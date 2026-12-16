#!/usr/bin/env bash
# Builds Tallhorn (Bison) for release: the disk image people download, the only way it's distributed (ADR 0022).
#
#   scripts/release.sh dmg                       archive → checks → Developer ID export → notarize and staple the app →
#                                                Tallhorn.dmg → sign, notarize and staple it → Gatekeeper checks →
#                                                latest.json. It sends the build to Apple, and publishes nothing.
#   scripts/release.sh check-address <app>       the check `dmg` runs on the address for newer versions
#   scripts/release.sh write-latest <app> <file> writes the file at that address, from the app it describes
#
# Signing is automatic, the same as Product ▸ Archive in Xcode: Xcode creates the certificates and profiles.
# BUILD_NUMBER overrides the build number (default: a UTC timestamp).
#
# The team comes from app/config/Team.local.xcconfig, which Git ignores and which holds one line:
# DEVELOPMENT_TEAM = <your team ID>. TEAM_CONFIG names another file to use instead (for tests), by an absolute path or
# one relative to the folder the script is called from.
#
# `dmg` also needs, once per Mac (the script checks both first and says how):
#   - a Developer ID Application certificate for the team (Xcode ▸ Settings ▸ Accounts ▸ Manage Certificates);
#   - notarytool credentials in the keychain under NOTARY_PROFILE (default "bison-notary"):
#       xcrun notarytool store-credentials bison-notary --apple-id <Apple ID> --team-id <team>
#     (it asks for an app-specific password from account.apple.com). No secret is stored in the repo.
#
# On GitHub (.github/workflows/release.yml, docs/release/ci.md) `dmg` is given what that Mac doesn't have:
#   - DIRECT_PROFILE_SPECIFIER, a Developer ID provisioning profile: it then signs with that profile and the certificate
#     in the keychain, and Xcode manages nothing. Automatic Developer ID signing with a key is broken (FB16835802).
#   - ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID, an App Store Connect key for notarytool instead of the keychain's login.
set -euo pipefail
called_from="$PWD"
team_file="${TEAM_CONFIG:-}"
[[ -z "$team_file" || "$team_file" == /* ]] || team_file="$PWD/$team_file"
cd "$(dirname "$0")/.."

# Where the download learns of a newer version (UPD-01). The website forwards it to the newest GitHub release. Every
# copy ever downloaded asks here, so it can't change. Nothing in the app's source holds it.
latest_address="https://tallhorn.app/latest.json"

mode="${1:-}"
usage() {
  echo "usage: scripts/release.sh dmg | check-address <app> | write-latest <app> <file>" >&2
  exit 64
}

# project.yml leaves the address empty, so a build from source never asks for a newer version (UPD-03). The download has
# to have it, exactly: a wrong one couldn't be corrected in copies already out there.
check_address() {
  local app="$1" info="$1/Contents/Info.plist" value
  plutil -lint -s "$info" >/dev/null 2>&1 || { echo "no readable Info.plist in $app" >&2; return 1; }
  # The dot keeps a line break at the end, which $(…) would drop.
  value=$(plutil -extract TallhornLatestVersionURL raw -n -o - "$info" 2>/dev/null || true; printf .)
  if [[ "$value" != "$latest_address." ]]; then
    echo "the download must have the update address $latest_address" >&2
    return 1
  fi
}

# The file at that address. The app accepts two or three short numbers and refuses the whole file otherwise, so a
# version it couldn't read stops the release here.
write_latest() {
  local app="$1" file="$2" info="$1/Contents/Info.plist" number='(0|[1-9][0-9]{0,3})' version minimum value LC_ALL=C
  # The dots as in check_address.
  version=$(plutil -extract CFBundleShortVersionString raw -n -o - "$info" 2>/dev/null || true; printf .)
  minimum=$(plutil -extract LSMinimumSystemVersion raw -n -o - "$info" 2>/dev/null || true; printf .)
  version="${version%.}" minimum="${minimum%.}"
  for value in "$version" "$minimum"; do
    if ! [[ "$value" =~ ^$number(\.$number){1,2}$ ]]; then
      echo "latest.json needs versions of two or three numbers, and $app says version \"$version\", macOS \"$minimum\"" >&2
      return 1
    fi
  done
  printf '{"minimumMacOS":"%s","version":"%s"}\n' "$minimum" "$version" > "$file"
}

absolute() { case "$1" in /*) echo "$1" ;; *) echo "$called_from/$1" ;; esac; }
case "$mode" in
  dmg) [[ $# -eq 1 ]] || usage ;;
  check-address)
    [[ $# -eq 2 && -n "$2" ]] || usage
    check_address "$(absolute "$2")"
    exit ;;
  write-latest)
    [[ $# -eq 3 && -n "$2" && -n "$3" ]] || usage
    write_latest "$(absolute "$2")" "$(absolute "$3")"
    exit ;;
  *) usage ;;
esac

# Read as Xcode reads the file: the last assignment counts, and a comment after the value doesn't.
team=$(sed -nE '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/{
  s,^[^=]*=[[:space:]]*,,
  s,[[:space:]]*(//.*)?$,,
  p
}' "${team_file:-config/Team.local.xcconfig}" 2>/dev/null | tail -1) || team=""
if ! LC_ALL=C grep -Eqx '[A-Z0-9]{10}' <<<"$team"; then
  echo "no signing team: put DEVELOPMENT_TEAM = <your team ID> in app/config/Team.local.xcconfig" >&2
  exit 1
fi
# The project reads Team.local.xcconfig by itself; a team from another file has to win over it. The command line only
# refers to the environment, because xcodebuild prints its command line (and any -xcconfig file) in the log.
team_setting=()
if [[ -n "$team_file" ]]; then
  export RELEASE_TEAM="$team"
  team_setting=('DEVELOPMENT_TEAM=$(RELEASE_TEAM)')
fi

version=$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' project.yml | head -1)
build="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
profile="${NOTARY_PROFILE:-bison-notary}"
notary=(--keychain-profile "$profile")
if [[ -n "${ASC_KEY_PATH:-}${ASC_KEY_ID:-}${ASC_ISSUER_ID:-}" ]]; then
  if [[ -z "${ASC_KEY_PATH:-}" || -z "${ASC_KEY_ID:-}" || -z "${ASC_ISSUER_ID:-}" ]]; then
    echo "an App Store Connect key needs all three: ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID" >&2
    exit 1
  fi
  notary=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
fi
direct_profile="${DIRECT_PROFILE_SPECIFIER:-}"

# Before the long build: what only the user can set up, the certificate and the notarization login.
identity=$(security find-identity -v -p codesigning \
  | sed -n "s/^ *[0-9]*) \([0-9A-F]\{40\}\) \"Developer ID Application: .* ($team)\"$/\1/p" | head -1)
if [[ -z "$identity" ]]; then
  cat >&2 <<EOF
No "Developer ID Application" certificate for your team in the keychain.
Create it once: Xcode ▸ Settings ▸ Accounts ▸ (your team) ▸ Manage Certificates… ▸ + ▸ Developer ID Application.
(Only the team's Account Holder can create one.)
EOF
  exit 1
fi
if ! xcrun notarytool history "${notary[@]}" >/dev/null 2>&1; then
  if [[ "${notary[0]}" == "--key" ]]; then
    echo "Apple's notary service doesn't accept the App Store Connect key in ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID" >&2
    exit 1
  fi
  cat >&2 <<EOF
No working notarytool credentials named "$profile" in the keychain.
Store them once (it asks for an app-specific password, made at https://account.apple.com ▸ Sign-In and Security):
  xcrun notarytool store-credentials $profile --apple-id <your Apple ID> --team-id <your team ID>
Or set NOTARY_PROFILE to the name of credentials you already stored.
EOF
  exit 1
fi
echo "▸ Tallhorn $version ($build) with Developer ID for download"
xcodegen generate --spec project.yml >/dev/null
out=build/release-dmg
rm -rf "$out" && mkdir -p "$out"

# Errors must stop the release: no "|| true", and plain output when xcbeautify isn't installed.
pretty=(cat)
command -v xcbeautify >/dev/null && pretty=(xcbeautify)
# The download adds a keychain access group (see Bison-Direct.entitlements) and the address for newer versions, which
# project.yml leaves empty.
settings=(CODE_SIGN_ENTITLEMENTS=Apps/Bison/Bison-Direct.entitlements LATEST_VERSION_URL="$latest_address")
# With a profile of its own, Xcode may neither choose nor make one.
managed=(-allowProvisioningUpdates)
if [[ -n "$direct_profile" ]]; then
  managed=()
  # For the app alone (project.yml): the packages are signed as in every other build.
  settings+=(APP_SIGN_STYLE=Manual APP_SIGN_IDENTITY="Developer ID Application" APP_PROFILE_SPECIFIER="$direct_profile")
fi
# Packages come only from the tracked Package.resolved (Bison.xcodeproj/project.xcworkspace/xcshareddata/swiftpm),
# the versions that were tested and listed in the Acknowledgements.
xcodebuild -project Bison.xcodeproj -scheme Bison -configuration Release -onlyUsePackageVersionsFromResolvedFile \
  -archivePath "$out/Bison.xcarchive" -destination 'generic/platform=macOS' ${managed[@]+"${managed[@]}"} \
  CURRENT_PROJECT_VERSION="$build" "${settings[@]}" \
  ${team_setting[@]+"${team_setting[@]}"} archive | "${pretty[@]}"
[[ -d "$out/Bison.xcarchive" ]] || { echo "archive failed" >&2; exit 1; }

app="$out/Bison.xcarchive/Products/Applications/Tallhorn.app"
echo "▸ Checking the sandbox and that no helper is embedded"
codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert json -o - - \
  | grep '"com.apple.security.app-sandbox":true' >/dev/null || { echo "app isn't sandboxed" >&2; exit 1; }
if [[ -n "$(find "$app/Contents" -name 'bison-mcp')" ]]; then echo "bison-mcp must not ship in this build" >&2; exit 1; fi
echo "▸ Checking the privacy manifest and that the binary isn't instrumented for coverage"
[[ -f "$app/Contents/Resources/PrivacyInfo.xcprivacy" ]] || { echo "PrivacyInfo.xcprivacy is missing" >&2; exit 1; }
plutil -lint -s "$app/Contents/Resources/PrivacyInfo.xcprivacy" || exit 1
# grep reads to the end (no -q): under pipefail, otool killed by SIGPIPE would make the test read false.
if otool -l "$app/Contents/MacOS/Tallhorn" | grep '__llvm_prf' >/dev/null; then
  echo "the release binary carries coverage instrumentation" >&2
  exit 1
fi

echo "▸ Checking the address for newer versions"
check_address "$app" || exit 1

options="$out/ExportOptions.plist"
cp config/ExportOptions-DeveloperID.plist "$options"
/usr/libexec/PlistBuddy -c "Set :teamID $team" "$options"
if [[ -n "$direct_profile" ]]; then
  /usr/libexec/PlistBuddy -c "Set :signingStyle manual" \
    -c "Add :signingCertificate string Developer ID Application" \
    -c "Add :provisioningProfiles dict" \
    -c "Add :provisioningProfiles:app.tallhorn string $direct_profile" "$options"
fi
xcodebuild -exportArchive -archivePath "$out/Bison.xcarchive" -exportOptionsPlist "$options" \
  -exportPath "$out/export" ${managed[@]+"${managed[@]}"} | "${pretty[@]}"

# MARK: - Notarize, package, notarize again

exported="$out/export/Tallhorn.app"
[[ -d "$exported" ]] || { echo "export produced no Tallhorn.app" >&2; exit 1; }
echo "▸ Checking the Developer ID signature, hardened runtime, profile and entitlements"
codesign --verify --deep --strict "$exported" || { echo "the exported app's signature doesn't verify" >&2; exit 1; }
details=$(codesign -dvv "$exported" 2>&1)
grep "Authority=Developer ID Application" <<<"$details" >/dev/null || { echo "not signed with Developer ID" >&2; exit 1; }
grep "flags=.*runtime" <<<"$details" >/dev/null || { echo "hardened runtime is off" >&2; exit 1; }
grep "Timestamp=" <<<"$details" >/dev/null || { echo "the signature has no secure timestamp" >&2; exit 1; }
[[ -f "$exported/Contents/embedded.provisionprofile" ]] || { echo "no Developer ID provisioning profile" >&2; exit 1; }
granted=$(codesign -d --entitlements - --xml "$exported" 2>/dev/null | plutil -convert json -o - -)
for key in com.apple.security.app-sandbox com.apple.application-identifier keychain-access-groups; do
  grep "\"$key\"" <<<"$granted" >/dev/null || { echo "the signed app lacks $key" >&2; exit 1; }
done
# And that they name this app: the group is where its secrets are, for good (ADR 0023).
for name in "\"com.apple.application-identifier\":\"$team.app.tallhorn\"" \
  "\"keychain-access-groups\":[\"$team.app.tallhorn\"]"; do
  grep -F "$name" <<<"$granted" >/dev/null \
    || { echo "the signed app's identifier or keychain group isn't app.tallhorn's: check the profile" >&2; exit 1; }
done
if grep '"com.apple.security.get-task-allow":true' <<<"$granted" >/dev/null; then
  echo "get-task-allow is on: notarization would refuse it" >&2
  exit 1
fi
# Nothing more either: what the entitlements file asks for, and the two names signing itself adds.
keys() { plutil -convert xml1 -o - "$1" | sed -n 's,.*<key>\(.*\)</key>.*,\1,p'; }
asked=$(keys Apps/Bison/Bison-Direct.entitlements)
while IFS= read -r key; do
  case "$key" in com.apple.application-identifier | com.apple.developer.team-identifier) continue ;; esac
  grep -Fx "$key" <<<"$asked" >/dev/null \
    || { echo "the signed app has an entitlement nobody asked for: $key" >&2; exit 1; }
done < <(keys - <<<"$granted")

# Notarizes one file and staples the ticket to `staple` (the app inside a zip, or the DMG itself).
notarize() {
  local file="$1" staple="$2" result id status attempt
  echo "▸ Notarizing $(basename "$file") (usually a few minutes, 60 at most)"
  # A dropped connection mustn't cost the whole build. Once Apple has the file it has an id, and isn't sent it again.
  for attempt in 1 2 3; do
    result=$(xcrun notarytool submit "$file" "${notary[@]}" --wait --timeout 60m --output-format json) || true
    id=$(plutil -extract id raw -o - - <<<"$result" 2>/dev/null || true)
    [[ -z "$id" && "$attempt" -lt 3 ]] || break
    echo "  Apple's notary service didn't take it; trying again in 30 seconds"
    sleep 30
  done
  status=$(plutil -extract status raw -o - - <<<"$result" 2>/dev/null || true)
  if [[ "$status" != "Accepted" ]]; then
    echo "notarization ${status:-failed} for $(basename "$file")" >&2
    [[ -n "$id" ]] && xcrun notarytool log "$id" "${notary[@]}" >&2 || true
    exit 1
  fi
  xcrun stapler staple -q "$staple"
  xcrun stapler validate -q "$staple" || { echo "stapling $(basename "$staple") failed" >&2; exit 1; }
}

zip="$out/Bison-$version.zip"
ditto -c -k --keepParent "$exported" "$zip"
notarize "$zip" "$exported"
rm -f "$zip"

echo "▸ Packaging the DMG"
# The same name in every release: the website and the README link to the newest release's Tallhorn.dmg.
dmg="$out/Tallhorn.dmg"
stage="$out/dmg"
mkdir -p "$stage"
ditto "$exported" "$stage/Tallhorn.app"
ln -s /Applications "$stage/Applications"
# hdiutil sometimes fails with "Resource busy" while another process still looks at the files.
for attempt in 1 2 3; do
  hdiutil create -quiet -volname "Tallhorn $version" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dmg" && break
  [[ "$attempt" -lt 3 ]] || { echo "hdiutil couldn't make the disk image" >&2; exit 1; }
  sleep 10
done
rm -rf "$stage"
codesign --sign "$identity" --timestamp "$dmg"
notarize "$dmg" "$dmg"

# GitHub's Macs have Gatekeeper turned off, and spctl then says nothing about who notarized a file. There, codesign asks
# for the same ticket.
notarized() {
  local file="$1"; shift
  if spctl --status 2>/dev/null | grep "assessments enabled" >/dev/null; then
    spctl -a "$@" -vv "$file" 2>&1 | grep "source=Notarized Developer ID" >/dev/null
  else
    codesign --verify --strict --check-notarization -R=notarized "$file" 2>/dev/null
  fi
}
echo "▸ Gatekeeper checks"
notarized "$exported" -t exec || { echo "Gatekeeper doesn't accept the app as notarized" >&2; exit 1; }
notarized "$dmg" -t open --context context:primary-signature \
  || { echo "Gatekeeper doesn't accept the DMG as notarized" >&2; exit 1; }
write_latest "$exported" "$out/latest.json"
echo "✓ $dmg and $out/latest.json — signed, notarized and stapled. Nothing is published."
