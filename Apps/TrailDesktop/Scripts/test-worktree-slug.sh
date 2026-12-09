#!/usr/bin/env bash
# Checks worktree-slug.sh against throwaway git repos. Run: scripts/test-worktree-slug.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/worktree-slug.sh"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
failures=0

expect() {
  local folder="$1" expected="$2" actual
  mkdir -p "$SCRATCH/$folder/sub"
  git -C "$SCRATCH/$folder" init -q
  actual="$("$SCRIPT" "$SCRATCH/$folder/sub" 2>/dev/null)"
  if [[ "$actual" == "$expected" ]]; then
    echo "ok   '$folder' -> $actual"
  else
    echo "FAIL '$folder' -> $actual (expected $expected)"
    failures=$((failures + 1))
  fi
}

expect "device-selection-per-window" "device-selection-per-window"
expect "Trail-swift-first-platform" "trail-swift-first-platform"
expect "My Trail_Work.2" "my-trail-work-2"
expect "--Édge--" "dge"
expect "___" "default"

# Outside git: the folder's own name.
mkdir -p "$SCRATCH/plain/No Git"
actual="$("$SCRIPT" "$SCRATCH/plain/No Git" 2>/dev/null)"
if [[ "$actual" == "no-git" ]]; then echo "ok   no git -> $actual"; else echo "FAIL no git -> $actual"; failures=$((failures + 1)); fi

# The same worktree gives the same slug every time.
[[ "$("$SCRIPT" "$SCRATCH/device-selection-per-window")" == "$("$SCRIPT" "$SCRATCH/device-selection-per-window/sub")" ]] \
  && echo "ok   stable" || { echo "FAIL stable"; failures=$((failures + 1)); }

exit "$failures"
