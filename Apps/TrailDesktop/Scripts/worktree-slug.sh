#!/usr/bin/env bash
# Prints the slug of the git worktree that holds <path> (default: this script's checkout).
#
# A Debug build's bundle id is `app.vivaz.Trail.dev.<slug>`: stable for a worktree across every
# build (a per-build id would make LaunchServices, UserDefaults and TCC see a new app each time),
# and different between worktrees, so their builds stop sharing preferences and saved state.
# The slug is the worktree folder's name, lowercased, with anything outside [a-z0-9] as one `-`.
# Two worktrees with the same folder name (in different parents) get the same slug and share again;
# readability wins over that case. Name worktrees apart.
set -euo pipefail

path="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
top="$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)"
if [[ -z "$top" ]]; then
  echo "worktree-slug: $path is not in a git worktree; using the folder name" >&2
  top="$path"
fi

slug="$(basename "$top" \
  | tr '[:upper:]' '[:lower:]' \
  | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
echo "${slug:-default}"
