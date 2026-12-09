#!/usr/bin/env bash
# Opens the Trail Desktop build that build.sh made (nothing is compiled here):
# run (default) | --debug (lldb) | --logs | --telemetry | --verify.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_xcode.sh"

MODE="${1:-run}"
# What the app logs under (DesktopLog.swift); the bundle id differs per worktree in Debug.
LOG_SUBSYSTEM="app.vivaz.trail.desktop"

# Ask Xcode where it placed this build instead of duplicating or overriding its
# central DerivedData location.
BUILD_SETTINGS="$(measure_step "locate Xcode build products" xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildSettings)"
TARGET_BUILD_DIR="$(awk -F ' = ' '/^[[:space:]]*TARGET_BUILD_DIR = / { print $2; exit }' <<<"$BUILD_SETTINGS")"
if [[ -z "$TARGET_BUILD_DIR" ]]; then
  echo "Could not resolve TrailDesktop's build products directory from Xcode (run build.sh first)" >&2
  exit 1
fi

APP_BUNDLE="$TARGET_BUILD_DIR/$APP_NAME.app"
# Not `$APP_NAME`: the bundle is Trail.app but its executable is TrailDesktop, so the
# `trail` CLI beside it cannot collide with it on a case-insensitive volume.
APP_BINARY="$APP_BUNDLE/Contents/MacOS/TrailDesktop"
TRAILD_BINARY="$APP_BUNDLE/Contents/MacOS/traild"

if [[ ! -x "$APP_BINARY" || ! -x "$TRAILD_BINARY" ]]; then
  echo "Trail.app is missing its app executable or sibling traild helper (run build.sh first)" >&2
  exit 1
fi

# Debug: app.vivaz.Trail.dev.<worktree slug> (project.yml). Printed so the owner knows which
# `defaults` domain and TCC row this build uses.
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist")"
echo "Trail Debug bundle id: $BUNDLE_ID"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Every build declares the `trail` URL scheme, the `.trailcapture` type and its QuickLook
# extension, whatever its bundle id; with several registered, a device link, the Dock or Spotlight
# would open whichever one LaunchServices picks. Keep only this build registered among the
# development builds (matched by path). An installed release app (outside any build products
# folder) stays registered: it is the only `app.vivaz.Trail`, and unregistering it would leave
# Spotlight and its QuickLook extension without it.
claim_launch_services() {
  local path paths
  # A pipe, not `done < <(...)`: process substitution is a syntax error under `sh` (POSIX mode),
  # so the script must parse when someone runs it as `sh run.sh`.
  paths="$("$LSREGISTER" -dump 2>/dev/null \
    | sed -nE "s|^path:[[:space:]]+(.*/$APP_NAME\.app) \(0x[0-9a-f]+\)$|\1|p" \
    | sort -u)" || true
  printf '%s\n' "$paths" | while IFS= read -r path; do
    if [[ -n "$path" && "$path" != "$APP_BUNDLE" && "$path" == */Build/Products/* ]]; then
      "$LSREGISTER" -u "$path" >/dev/null 2>&1 || echo "Could not unregister $path" >&2
    fi
  done
  "$LSREGISTER" -f "$APP_BUNDLE"
}

# The owner keeps Trail on the external monitor. Stage Manager drops a new window on the display
# in focus and overwrites the saved frame, so the app itself moves its window when asked
# (TrailOpenOnExternalDisplay). Never `open -g`: it leaves the window in the built-in's strip.
# Quits this build's running copies first: `open -n` always starts another one. The bundle is
# Trail.app but its executable is TrailDesktop, and only this build's path is matched, so
# other worktrees' builds and the release app keep running.
quit_previous() {
  local executable="$APP_BUNDLE/Contents/MacOS/TrailDesktop"
  pkill -f "^$executable" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    pgrep -f "^$executable" >/dev/null 2>&1 || return 0
    sleep 0.1
  done
  pkill -9 -f "^$executable" >/dev/null 2>&1 || true
}

open_app() {
  claim_launch_services
  quit_previous
  /usr/bin/open -n "$APP_BUNDLE" --args -TrailOpenOnExternalDisplay YES
}

case "$MODE" in
  run)
    open_app
    ;;
  --debug|debug)
    exec lldb -- "$APP_BINARY"
    ;;
  --logs|logs)
    open_app
    exec /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
    ;;
  --telemetry|telemetry)
    open_app
    exec /usr/bin/log stream --info --style compact --predicate "subsystem == \"$LOG_SUBSYSTEM\""
    ;;
  --verify|verify)
    open_app
    for _ in {1..20}; do
      if pgrep -x "$APP_NAME" >/dev/null; then
        exit 0
      fi
      sleep 0.25
    done
    echo "$APP_NAME did not remain running after launch" >&2
    exit 1
    ;;
  *)
    echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2
    exit 2
    ;;
esac
