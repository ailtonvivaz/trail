#!/usr/bin/env bash
# Debug build phase: fails when Generated/Worktree.xcconfig names another worktree than the one
# being built (a renamed or moved worktree opened in Xcode without regenerating). Building on would
# give this worktree another one's bundle id, defaults and TCC row.
set -euo pipefail

[[ "${CONFIGURATION:-}" == "Debug" ]] || exit 0
# Xcode runs a copy of this script from its build folder, so the project folder comes from SRCROOT.
ROOT_DIR="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
expected="$("$ROOT_DIR/Scripts/worktree-slug.sh" "$ROOT_DIR")"
if [[ "${TRAIL_WORKTREE_SLUG:-}" != "$expected" ]]; then
  echo "error: Debug bundle id slug is '${TRAIL_WORKTREE_SLUG:-}' but this worktree is '$expected'. Run scripts/generate-project.sh." >&2
  exit 1
fi
