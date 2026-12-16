#!/usr/bin/env bash
# Puts Tallhorn.dmg and latest.json in a draft release on GitHub. Run by .github/workflows/release.yml, for the tag
# v<version>. It never publishes: the maintainer does, on GitHub, after trying the disk image.
#
#   scripts/github-draft.sh check   before the build: everything that can be wrong with the tag, the commit or the notes
#   scripts/github-draft.sh         after `make dmg`: the same checks, the two files, then the draft. Needs GH_TOKEN.
set -euo pipefail
cd "$(dirname "$0")/../.."

repository="tallhornapp/tallhorn"
stop() { echo "$1" >&2; exit 1; }

mode="${1:-draft}"
[[ $# -eq 0 || ( $# -eq 1 && "$mode" == "check" ) ]] || { echo "usage: scripts/github-draft.sh [check]" >&2; exit 64; }

[[ "${GITHUB_REPOSITORY:-}" == "$repository" ]] || stop "this isn't $repository"
version=$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' app/project.yml | head -1)
[[ "${GITHUB_REF_TYPE:-}" == "tag" ]] || stop "this run isn't for a tag"
tag="${GITHUB_REF_NAME:-}"
[[ -n "$version" && "$tag" == "v$version" ]] || stop "the tag says ${tag#v}, the project says $version"
git merge-base --is-ancestor HEAD refs/remotes/origin/main 2>/dev/null || stop "this commit isn't on main"
notes="docs/release/notes/$version.md"
[[ -s "$notes" ]] || stop "no release notes: write $notes"
if [[ "$mode" == "check" ]]; then
  echo "✓ $tag is the project's version, its commit is on main and its notes are written"
  exit 0
fi

image="app/build/release-dmg/Tallhorn.dmg"
latest="app/build/release-dmg/latest.json"
[[ -s "$image" && -s "$latest" ]] || stop "Tallhorn.dmg or latest.json is missing"
latest_version=$(plutil -extract version raw -o - "$latest" 2>/dev/null) || latest_version="nothing"
[[ "$latest_version" == "$version" ]] || stop "latest.json says $latest_version, the project says $version"

# The build takes an hour or so. The draft is for the commit it was built from, not for one the tag was moved to.
# "tags/", because a branch can have the same name.
tagged=$(gh api "repos/$repository/commits/tags/$tag" --jq .sha) || stop "GitHub didn't say which commit $tag is"
[[ "$tagged" == "$(git rev-parse HEAD)" ]] || stop "$tag was moved to another commit during the build"
# With a token that can write, the list has the drafts too.
releases=$(gh release list --repo "$repository" --limit 1000 --json tagName --jq '.[].tagName') \
  || stop "GitHub didn't list the releases"
if grep -Fx "$tag" <<<"$releases" >/dev/null; then stop "$tag already exists as a release or draft"; fi

# --verify-tag: never make a tag. No --target: the workflow's token may not tag a commit that changes a workflow.
gh release create "$tag" "$image" "$latest" --repo "$repository" --draft --verify-tag --title "Tallhorn $version" \
  --notes-file "$notes" || stop "GitHub didn't make the draft"
echo "✓ The draft is ready: https://github.com/$repository/releases. Nothing is published."
