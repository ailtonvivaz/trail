#!/usr/bin/env bash
# Writes Apps/Signing.local.xcconfig (ignored by git) from TRAIL_DEVELOPMENT_TEAM, so a contributor
# can set the Apple team with one environment variable instead of editing a file. Does nothing when
# the variable is unset, leaving any hand-written local file as it is.
set -euo pipefail

APPS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../Apps" && pwd)"
TARGET="$APPS_DIR/Signing.local.xcconfig"

team="${TRAIL_DEVELOPMENT_TEAM:-}"
[[ -n "$team" ]] || exit 0

# A team id is ten uppercase letters and digits; anything else would produce a broken xcconfig.
if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "TRAIL_DEVELOPMENT_TEAM must be a 10 character Apple team id." >&2
  exit 1
fi

# A local file written by hand (it may also set TRAIL_BUNDLE_ID_PREFIX) is never overwritten.
if [[ -f "$TARGET" ]] && ! head -n 1 "$TARGET" | grep -q '^// Written by scripts/write-signing-local.sh'; then
  echo "Apps/Signing.local.xcconfig was written by hand; TRAIL_DEVELOPMENT_TEAM is ignored." >&2
  exit 0
fi

content="// Written by scripts/write-signing-local.sh from TRAIL_DEVELOPMENT_TEAM. Not tracked by git.
DEVELOPMENT_TEAM = $team"
if [[ ! -f "$TARGET" ]] || ! printf '%s\n' "$content" | cmp -s - "$TARGET"; then
  printf '%s\n' "$content" >"$TARGET"
fi
