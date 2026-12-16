#!/usr/bin/env bash
# Sets Bison's marketing version (MARKETING_VERSION in project.yml, which Info.plist reads).
#
#   scripts/bump-version.sh               print the current version
#   scripts/bump-version.sh patch         0.1.0 → 0.1.1
#   scripts/bump-version.sh minor         0.1.0 → 0.2.0
#   scripts/bump-version.sh major         0.1.0 → 1.0.0
#   scripts/bump-version.sh 1.2.3         set it explicitly
#
# The build number isn't stored: release.sh stamps each archive with a UTC timestamp (or BUILD_NUMBER).
set -euo pipefail
cd "$(dirname "$0")/.."

spec=project.yml
current=$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' "$spec" | head -1)
[[ "$current" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || { echo "can't read MARKETING_VERSION from $spec" >&2; exit 1; }
major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}

case "${1:-}" in
  "") echo "$current"; exit 0 ;;
  patch) next="$major.$minor.$((patch + 1))" ;;
  minor) next="$major.$((minor + 1)).0" ;;
  major) next="$((major + 1)).0.0" ;;
  *)
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: bump-version.sh [patch|minor|major|X.Y.Z]" >&2; exit 64; }
    next="$1"
    ;;
esac

sed -i '' "s/^\( *MARKETING_VERSION: \)\"$current\"/\1\"$next\"/" "$spec"
echo "$current → $next"
