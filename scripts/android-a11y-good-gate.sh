#!/bin/zsh
# Device regression gate for the Android assistive tree (TalkBack focus port).
#
# Opens the Expo sample's Fixtures › Accessibility › Good screen and fails unless the
# assistive tree (`trail accessibility tree`) carries the non-control text that TalkBack reads:
# the heading, the section titles and the explanatory captions. React Native puts that text
# under non-important wrappers inside a focusable ReactScrollView, the exact shape the Runner
# used to prune.
#
# Usage: scripts/android-a11y-good-gate.sh <device> [trail-binary]
#   The Expo sample (com.trail.sample) must be installed as a Release build (no Metro).
set -euo pipefail

device=${1:?usage: android-a11y-good-gate.sh <device> [trail-binary]}
trail=${2:-$(dirname "$0")/../.build/out/Products/Debug/trail}

"$trail" app terminate com.trail.sample --device "$device" >/dev/null 2>&1 || true
"$trail" app open-url "trail-sample://fixtures/accessibility-good" --device "$device" >/dev/null
# Without a baseline, settled may time out on a screen that is already quiet (backlog D2); the
# tree read below is what the gate judges, so a timed-out wait is only reported.
"$trail" wait settled --device "$device" --app com.trail.sample --timeout-ms 8000 >/dev/null 2>&1 ||
  print -u2 "wait settled did not confirm a quiet screen; reading the tree anyway"

tree=$("$trail" accessibility tree --device "$device")

missing=0
expect() {
  if ! print -r -- "$tree" | grep -qF -- "$1"; then
    print -u2 "missing: $1"
    missing=$((missing + 1))
  fi
}

expect 'id="accessibility.good.heading"'
expect 'label="Accessibility control fixtures"'
expect 'label="Buttons" value="Buttons" [heading]'
expect 'label="State" value="State" [heading]'
expect 'label="Form" value="Form" [heading]'
expect 'label="The icon-only button carries a real'
expect 'label="The real label is \"Fixture note\"'
# Controls must stay where they were.
expect 'id="accessibility.good.labeled-button"'
expect 'id="accessibility.good.switch"'
expect 'id="accessibility.good.input"'

if (( missing > 0 )); then
  print -u2 "android-a11y-good-gate: FAIL ($missing missing)"
  print -r -- "$tree" >&2
  exit 1
fi
print "android-a11y-good-gate: PASS"
