#!/usr/bin/env bash
# Publishes the draft that release.yml built and a person tried: the same files, never another build.
#
# Usage: publish-draft.sh <folder to download to>
# Env:   VERSION, REPOSITORY (owner/name), GH_TOKEN (contents: write to see a draft, actions and pull-requests: read)
# Output (GITHUB_OUTPUT): sha256, of the DMG, for the Homebrew cask. A version already public is left as it is, so
# that a cask that failed can be written again.
set -euo pipefail

files="${1:?usage: publish-draft.sh <folder>}"
: "${VERSION:?}" "${REPOSITORY:?}" "${GITHUB_OUTPUT:?}"
tag="v$VERSION"
refuse() { echo "::error::$1" >&2; exit 1; }

release="$(gh release view "$tag" --repo "$REPOSITORY" --json isDraft,targetCommitish --jq '"\(.isDraft) \(.targetCommitish)"')" ||
  refuse "There is no draft of $tag. Run this workflow with publish off first, and try what it builds."
read -r draft commit <<<"$release"

mkdir -p "$files"
gh release download "$tag" --repo "$REPOSITORY" --dir "$files" --clobber
cd "$files"
for name in "Trail-$VERSION.dmg" "Trail-$VERSION.dmg.sha256" "Trail-$VERSION-dSYMs.zip" Trail.dmg appcast.xml \
  trail-linux-x86_64.tar.gz trail-linux-x86_64.tar.gz.sha256 trail-windows-x86_64.zip trail-windows-x86_64.zip.sha256 \
  install.sh install.ps1; do
  [[ -s "$name" ]] || refuse "$tag has no $name."
done
for name in "Trail-$VERSION.dmg" trail-linux-x86_64.tar.gz trail-windows-x86_64.zip; do
  actual="$(shasum -a 256 "$name")"
  [[ "$actual" == "$(<"$name.sha256")" ]] || refuse "$name: FAILED checksum verification."
done
cmp "Trail-$VERSION.dmg" Trail.dmg
# The apps that update themselves read this file: it must be of this version and of this DMG.
size="$(wc -c <"Trail-$VERSION.dmg" | tr -d ' ')"
grep -qF "<sparkle:version>$VERSION</sparkle:version>" appcast.xml || refuse "appcast.xml is not of $VERSION."
grep -qF "length=\"$size\"" appcast.xml || refuse "appcast.xml is not of this DMG."

if [[ "$draft" == true ]]; then
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || refuse "The draft of $tag names no commit ($commit)."
  # Reviewed code: on main, or in a pull request to it.
  place="$(gh api "repos/$REPOSITORY/compare/main...$commit" --jq .status)"
  if [[ "$place" != identical && "$place" != behind ]]; then
    requests="$(gh api "repos/$REPOSITORY/commits/$commit/pulls" --jq '[.[] | select(.base.ref == "main")] | length')"
    [[ "$requests" -gt 0 ]] || refuse "$commit is not on main nor in a pull request to it."
  fi
  passed="$(gh api "repos/$REPOSITORY/actions/workflows/ci.yml/runs?head_sha=$commit&status=success" --jq .total_count)"
  [[ "$passed" -gt 0 ]] || refuse "CI has not passed on $commit, which the draft was built from."
  # Compare the scripts people execute with the source of this draft, even if main has advanced.
  for name in install.sh install.ps1; do
    gh api "repos/$REPOSITORY/contents/scripts/$name?ref=$commit" -H 'Accept: application/vnd.github.raw+json' |
      cmp -s "$name" - || refuse "$name does not match the source at $commit."
  done
  gh release edit "$tag" --repo "$REPOSITORY" --draft=false --latest --target "$commit"
else
  echo "$tag is already public."
fi
echo "sha256=$(cut -d' ' -f1 "Trail-$VERSION.dmg.sha256")" >>"$GITHUB_OUTPUT"
