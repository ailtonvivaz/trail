#!/usr/bin/env bash
# Manual check: physical CLI actions that should show on the open mirror.
# Uses the CLI inside this worktree's built app, so it talks to that app's own daemon.
# Usage: script/uat_remote_touches.sh [device]   (device optional when only one is running)
set -euo pipefail

APP="${TRAIL_APP:-$(ls -dt "$HOME"/Library/Developer/Xcode/DerivedData/TrailDesktop-*/Build/Products/Debug/Trail.app | while read -r a; do
  pgrep -f "^$a/Contents/MacOS/TrailDesktop" >/dev/null && echo "$a" && break; done)}"
[[ -n "$APP" ]] || { echo "No running Trail.app from DerivedData; run script/build_and_run.sh first" >&2; exit 1; }
CLI="$APP/Contents/MacOS/trail"
DEVICE=(); [[ $# -gt 0 ]] && DEVICE=(--device "$1")
echo "CLI: $CLI"

step() { echo "▶ $*"; "$CLI" input "$@" "${DEVICE[@]}" >/dev/null; sleep 1.2; }

step tap --at 0.5,0.5
step double-tap --at 0.3,0.3
step long-press --at 0.7,0.4 --duration-ms 900
step swipe --from 0.5,0.8 --to 0.5,0.3 --duration-ms 500
step swipe --from 0.5,0.3 --to 0.5,0.8 --duration-ms 500
step drag --from 0.2,0.6 --to 0.8,0.6 --hold-ms 400 --duration-ms 700
echo "Done: each step should have drawn its touch (ring + trail) on the 2D and 3D mirrors."
