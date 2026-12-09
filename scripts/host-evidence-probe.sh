#!/bin/bash
# Collects the evidence the macOS 26 minimum needs from a Mac that is not the
# maintainer's: which toolchain Trail resolved, which input transport and clipboard route it picked,
# and whether input actually reaches the guest.
#
# READ-ONLY ON THE HOST. It never installs anything, never runs an Xcode first launch, never
# calls `xcode-select --switch`, and never writes outside its own output directory. The one
# thing it changes is the simulator it drives: it boots a device and sends taps to it.
#
# It does not build Trail. Point --trail at the CLI inside an installed Trail.app, which is
# where it ships:
#
#   /Applications/Trail.app/Contents/MacOS/trail
#
# Usage:
#   host-evidence-probe.sh [--trail /path/to/trail] [--out DIR] [--device UDID]
#
# Send the whole output directory back — summary.txt is the overview, and the raw files beside
# it are what answer the follow-up questions without another round trip.
#
# Output: one directory with the raw output of every probe plus summary.txt.

set -u -o pipefail

TRAIL=""
OUT=""
DEVICE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --trail) TRAIL="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --device) DEVICE="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

# Where the CLI lives for someone who installed the DMG, before anything on PATH: a machine with
# the Node `trail` installed would otherwise answer every command here with the wrong program.
for candidate in "/Applications/Trail.app/Contents/MacOS/trail" \
                 "$HOME/Applications/Trail.app/Contents/MacOS/trail"; do
    [ -n "$TRAIL" ] && break
    [ -x "$candidate" ] && TRAIL="$candidate"
done
[ -n "$TRAIL" ] || TRAIL="$(command -v trail || true)"
if [ -z "$TRAIL" ] || [ ! -x "$TRAIL" ]; then
    echo "error: Trail.app not found. Install the DMG, or pass --trail with the path to" >&2
    echo "       <Trail.app>/Contents/MacOS/trail" >&2
    exit 2
fi
# Downloads, not the working directory: whoever runs this is following instructions in a
# terminal whose `cd` nobody can predict, and the output has to be somewhere they can find it
# without being told a path. It ends as a single .zip there, because the ask is "send this back"
# and a folder is not an attachment.
[ -n "$OUT" ] || OUT="$HOME/Downloads/trail-host-evidence-$(date +%Y%m%dT%H%M%S)"
mkdir -p "$OUT" || exit 1

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
say() { echo "$@" | tee -a "$OUT/summary.txt"; }
# Records a command's stdout, stderr and exit code without ever aborting the run.
run() {
    local name="$1"; shift
    { echo "\$ $*"; "$@" 2>&1; echo "[exit $?]"; } > "$OUT/$name.txt"
    echo "  $name -> $(tail -1 "$OUT/$name.txt")"
}

# One file to send back. `ditto` is macOS's own archiver and keeps the folder as the zip's root,
# so whoever opens it gets a named directory instead of loose files. The folder is removed only
# when the archive really exists: losing the evidence to a failed zip would waste the whole run,
# and this is someone else's Mac and someone else's time.
finish() {
    local archive="$OUT.zip"
    # Everything that belongs in the report has to be written BEFORE the folder is archived and
    # removed; `say` tees into summary.txt, so calling it afterwards fails and leaves a non-zero
    # exit plus three alarming "No such file or directory" lines on a run that went fine.
    say ""
    say "Collected in: $OUT"
    # `zip -X`, not ditto: ditto preserves extended attributes faithfully, and macOS stamps
    # every file it writes with `com.apple.provenance`, which cannot be stripped (`xattr -cr`
    # leaves it). Each stamped file then arrives with a 163-byte `._name` twin — half the
    # archive, carrying nothing. `-X` simply does not record attributes.
    if ( cd "$(dirname "$OUT")" && /usr/bin/zip -q -r -X "$archive" "$(basename "$OUT")" ) \
        && [ -s "$archive" ]; then
        rm -rf "$OUT"
        echo ""
        echo "Send this one file back:"
        echo "  $archive"
    else
        echo ""
        echo "Could not build the .zip. Send this folder instead:"
        echo "  $OUT"
    fi
}

say "# Trail host evidence"
say "started: $STARTED_AT"
say "trail:   $TRAIL"
say ""

say "## 1. The host, before Trail is asked anything"
run host-sw_vers /usr/bin/sw_vers
run host-xcode-select /usr/bin/xcode-select -p
run host-xcodebuild /usr/bin/xcodebuild -version
# Into the summary, not only the raw files: which macOS and which Xcode is the first thing
# anyone reading this report wants, and the whole reason it is being run on someone else's Mac.
say "  macOS: $(/usr/bin/sw_vers -productVersion 2>/dev/null) ($(/usr/bin/sw_vers -buildVersion 2>/dev/null))"
say "  Xcode: $(/usr/bin/xcodebuild -version 2>/dev/null | head -1) at $(/usr/bin/xcode-select -p 2>/dev/null)"
say "  every Xcode here: $(/usr/bin/find /Applications -maxdepth 1 -name 'Xcode*.app' 2>/dev/null | tr '\n' ' ')"
# Who owns the GLOBAL CoreSimulator. This is the variable the 2x2 matrix hides: the framework
# lives in /Library and belongs to whichever Xcode ran its first launch LAST, not to the
# selected one.
run host-system-resources /usr/sbin/pkgutil --pkg-info com.apple.pkg.XcodeSystemResources
CORESIM_PLIST=/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/Info.plist
run host-coresimulator /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$CORESIM_PLIST"
# `DTPlatformVersion` is the Xcode GENERATION the framework came from, and it is what Trail
# matches against. The receipt above is not evidence: PackageKit writes it even when it skips
# every component, so `pkgutil` reports which package ran last, never what is installed.
run host-coresimulator-generation /usr/libexec/PlistBuddy -c "Print :DTPlatformVersion" "$CORESIM_PLIST"
say "  CoreSimulator: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$CORESIM_PLIST" 2>/dev/null) from Xcode $(/usr/libexec/PlistBuddy -c 'Print :DTPlatformVersion' "$CORESIM_PLIST" 2>/dev/null)"

# The shared components are one set per Mac and they do NOT move together. A Mac
# can have CoreSimulator at 26 and still have CoreDevice, ROCKit and DVTDownloads at 27, because
# `installer` skips any component already newer. A mixed set is worth seeing at a glance.
for fw in CoreDevice CoreDeviceUtilities ROCKit DVTDownloads; do
    FW_PLIST="/Library/Developer/PrivateFrameworks/$fw.framework/Versions/A/Resources/Info.plist"
    if [ -f "$FW_PLIST" ]; then
        say "  $fw: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$FW_PLIST" 2>/dev/null)"
    else
        say "  $fw: absent"
    fi
done

# Device type profiles are version-checked separately and get skipped the same way. Two things
# hang on them: a profile older than the framework makes EVERY device "unavailable, device type
# profile not found", and `capabilities.displays` only exists from Xcode 27's profiles (405) —
# Trail reads it for panel count, and its absence used to fail every iOS capability that needs
# geometry.
PROFILES=/Library/Developer/CoreSimulator/Profiles/DeviceTypes
ONE_PROFILE="$(/usr/bin/find "$PROFILES" -maxdepth 1 -name 'iPhone*.simdevicetype' 2>/dev/null | sort | head -1)"
if [ -n "$ONE_PROFILE" ]; then
    say "  device type profile: $(basename "$ONE_PROFILE") v$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ONE_PROFILE/Contents/Info.plist" 2>/dev/null)"
    if /usr/libexec/PlistBuddy -c 'Print :capabilities:displays' \
        "$ONE_PROFILE/Contents/Resources/capabilities.plist" >/dev/null 2>&1; then
        say "  capabilities.displays: present (Xcode 27-era profile)"
    else
        say "  capabilities.displays: ABSENT (Xcode 26-era profile)"
    fi
else
    say "  device type profile: NONE FOUND under $PROFILES"
fi
# Device chrome. Also skipped by a downgrade, and the frames come from here.
if [ -d /Library/Developer/DeviceKit ]; then
    say "  DeviceKit: present ($(/usr/bin/find /Library/Developer/DeviceKit/Chrome -maxdepth 1 -name '*.devicechrome' 2>/dev/null | wc -l | tr -d ' ') chromes)"
else
    say "  DeviceKit: ABSENT"
fi
# The two guest services the transport and clipboard routes are chosen from. Presence is the
# fact; the binary existing in some Xcode proves nothing.
GUEST_LIBEXEC=/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Platforms/iphoneos/usr/libexec
for svc in dtuhidd dtpasteboardd; do
    if [ -e "$GUEST_LIBEXEC/$svc" ]; then echo "present" > "$OUT/guest-$svc.txt"; else echo "absent" > "$OUT/guest-$svc.txt"; fi
    say "  guest $svc: $(cat "$OUT/guest-$svc.txt")"
done
run host-runtimes /usr/bin/xcrun simctl list runtimes
run host-devices /usr/bin/xcrun simctl list devices available
say ""

say "## 2. What Trail resolved"
# The daemon has to be up first: the toolchain evidence -- which Xcode was resolved, how it was
# picked, and whether the global CoreSimulator payload is behind it -- comes from the host
# readiness probe, and `daemon status` on a stopped daemon reports only "stopped".
run trail-daemon-start "$TRAIL" daemon start
run trail-daemon-status "$TRAIL" daemon status --json
run trail-devices-list "$TRAIL" devices list --json
# The human form too, and into the summary: which Xcode Trail resolved and HOW it was picked is
# the single most important line in this report, and until now it reached only the raw files.
# `matched_simulator` means Trail silently used an Xcode other than the selected one, because
# the selected one cannot drive this Mac's simulator.
run trail-daemon-status-human "$TRAIL" daemon status
while IFS= read -r line; do say "  $line"; done < <(
    grep -E "toolchain |simulator payload|to put it back|: (ready|no usable|unavailable|not configured)" \
        "$OUT/trail-daemon-status-human.txt" 2>/dev/null
)
say ""

say "## 3. A device, started by Trail"
# Trail names devices its own way: the list answers the brief (`ref`, `name`), the short
# reference such as `57062547` resolves as a device selector, but a bare simctl UDID does NOT.
# The screenshot oracle speaks only simctl UDID: it is the one simctl lists whose first characters
# are Trail's `ref`. The pick itself comes from Trail's own list, never from simctl's -- picking
# there is what made every phase below fail on the first run.
SELECTED="$(/usr/bin/python3 - "$OUT/trail-devices-list.txt" "$DEVICE" "$OUT/host-devices.txt" <<'PYSEL'
import json, re, sys
try:
    text = open(sys.argv[1]).read()
    wanted = sys.argv[2] if len(sys.argv) > 2 else ""
    devices = json.loads(re.search(r"\{.*\}", text, re.S).group(0))["data"]["devices"]
except Exception:
    devices = []
try:
    udids = re.findall(r"[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}", open(sys.argv[3]).read())
except Exception:
    udids = []
for d in devices:
    if d.get("platform") != "ios" or d.get("environment") != "simulator":
        continue
    ref = d.get("ref", "")
    if wanted and wanted not in (ref, d.get("name")) and not wanted.split(":", 1)[-1].upper().startswith(ref.upper()):
        continue
    udid = next((u for u in udids if ref and u.upper().startswith(ref.upper())), "")
    print(ref, udid, d.get("name", ""), sep="\t")
    break
PYSEL
)"
DEVICE="$(printf '%s' "$SELECTED" | cut -f1)"
UDID="$(printf '%s' "$SELECTED" | cut -f2)"
DEVICE_NAME="$(printf '%s' "$SELECTED" | cut -f3)"
if [ -z "$DEVICE" ]; then
    say "  NO iOS SIMULATOR TRAIL CAN SEE — stopping before the input checks."
    say ""
    run trail-daemon-stop "$TRAIL" daemon stop
    finish
    exit 0
fi
say "  device: $DEVICE_NAME ($DEVICE)"
run trail-device-start "$TRAIL" devices start "$DEVICE"
run trail-session-probe "$TRAIL" session probe --device "$DEVICE" --json
say ""

say "## 4. Does input actually reach the guest?"
# The oracle is simctl, OUTSIDE Trail's own stream: if Trail's mirror were lying, a screenshot
# taken by Apple's tool would still tell the truth.
shot() { /usr/bin/xcrun simctl io "$UDID" screenshot "$OUT/$1.png" >/dev/null 2>&1; }
digest() { [ -f "$OUT/$1.png" ] && /usr/bin/shasum -a 256 "$OUT/$1.png" | cut -c1-16 || echo "none"; }

run trail-input-home "$TRAIL" home --device "$DEVICE"
shot shot-0-home
run trail-input-swipe-open "$TRAIL" input swipe --device "$DEVICE" --from 0.5,0.8 --to 0.5,0.3 --duration-ms 400
shot shot-1-after-swipe
run trail-input-tap "$TRAIL" tap --device "$DEVICE" --at 0.5,0.5
shot shot-2-after-tap

A="$(digest shot-0-home)"; B="$(digest shot-1-after-swipe)"; C="$(digest shot-2-after-tap)"
say "  screen digest home=$A swipe=$B tap=$C"
# A missing screenshot is not a failed input: saying so would hand back the "input had no effect"
# symptom for a run where nothing was ever measured.
verdict() {
    if [ "$1" = "none" ] || [ "$2" = "none" ]; then
        say "  $3: NO SCREENSHOT — not evaluated"
    elif [ "$1" != "$2" ]; then
        say "  $3 CHANGED the screen"
    else
        say "  $3 did NOT change the screen  <-- input had no effect"
    fi
}
verdict "$A" "$B" "swipe"
verdict "$B" "$C" "tap"
say ""

say "## 4b. Perception — the host accessibility tree"
# Perception is AXPTranslator, in-process against the host CoreSimulator: no xcodebuild, no DVT,
# nothing installed in the guest. If it fails on a host, that host cannot read the screen
# semantically at all, which is the question this script exists for.
run trail-app-launch "$TRAIL" app launch com.apple.Preferences --device "$DEVICE"
run trail-snapshot "$TRAIL" snapshot --app com.apple.Preferences --device "$DEVICE" --json
if grep -q '"status":"success"' "$OUT/trail-snapshot.txt" 2>/dev/null; then
    say "  PERCEPTION WORKS on this host"
else
    say "  perception FAILED — see trail-snapshot.txt"
fi
say ""

say "## 4c. The accessibility tree and its hit-test"
run trail-ax-tree "$TRAIL" accessibility tree --device "$DEVICE" --json
run trail-ax-hit-test "$TRAIL" accessibility hit-test --device "$DEVICE" --x 0.5 --y 0.5 --json
if grep -q '"status":"success"' "$OUT/trail-ax-tree.txt" 2>/dev/null; then
    # Node count, so a tree that answers but is empty does not read as a win. Counted on
    # `depth`, which every node carries: `role` and `label` are optional and the encoder drops
    # them when nil, so counting those would undercount a real tree.
    NODES="$(tr ',' '\n' < "$OUT/trail-ax-tree.txt" | grep -c '"depth"' 2>/dev/null || echo 0)"
    say "  AX TREE WORKS (~$NODES nodes)"
else
    say "  AX tree FAILED — see trail-ax-tree.txt"
fi
if grep -q '"status":"success"' "$OUT/trail-ax-hit-test.txt" 2>/dev/null; then
    say "  AX hit-test at 0.5,0.5 answered"
else
    say "  AX hit-test FAILED — see trail-ax-hit-test.txt"
fi
say ""

say "## 4d. Input aimed at an element"
# `tap "<label>"` resolves through the accessibility tree, so it must work wherever 4c worked.
# The verdict reads the command's own result, not the screen: the screenshot oracle proves
# nothing. The target is Settings' own accessibility id, which does not depend on the
# guest's language.
EL="com.apple.settings.general"
run trail-app-launch-4d "$TRAIL" app launch com.apple.Preferences --device "$DEVICE"
run trail-input-tap-label "$TRAIL" tap "$EL" --app com.apple.Preferences --device "$DEVICE" --json
if grep -q '"status":"success"' "$OUT/trail-input-tap-label.txt" 2>/dev/null; then
    say "  tap by label: SUCCEEDED"
elif grep -q 'target_not_found\|element_not_found' "$OUT/trail-input-tap-label.txt" 2>/dev/null; then
    say "  tap by label: reached the resolver but found no element — NOT a pass; read trail-input-tap-label.txt"
else
    say "  tap by label: FAILED — see trail-input-tap-label.txt"
fi
say ""

say "## 5. Clipboard round trip"
MARK="trail-evidence-$RANDOM"
run trail-clipboard-write "$TRAIL" clipboard write --device "$DEVICE" "$MARK"
run trail-clipboard-read "$TRAIL" clipboard read --device "$DEVICE"
if grep -q "$MARK" "$OUT/trail-clipboard-read.txt" 2>/dev/null; then
    say "  clipboard round trip OK"
else
    say "  clipboard round trip FAILED (expected $MARK)"
fi
say ""

say "## 6. Which transport and which route Trail chose"
# Both are logged at `notice`, so they survive in the unified log without enabling debug.
# Every Trail line is under the one subsystem app.vivaz.trail (the area is the category). A build
# from before that had four subsystems under the same prefix, so the match stays a prefix.
/usr/bin/log show --last 10m --style compact \
    --predicate 'subsystem BEGINSWITH "app.vivaz.trail"' > "$OUT/oslog-trail.txt" 2>&1
grep -E "input transport|Clipboard route" "$OUT/oslog-trail.txt" > "$OUT/oslog-routes.txt" 2>/dev/null
if [ -s "$OUT/oslog-routes.txt" ]; then
    while IFS= read -r line; do say "  $line"; done < "$OUT/oslog-routes.txt"
else
    say "  NOTHING FOUND. Without these two lines the run proves nothing about the transport."
fi
say ""

say "## 7. Trail's own diagnostics archive"
# The same .zip a user gets from Help > Export Diagnostics: Trail's log files (debug included),
# the host facts, doctor, devices and recent errors, taken while the daemon is still up. A build
# without the command records the failure and the run goes on.
run trail-diagnostics-export "$TRAIL" diagnostics export --output "$OUT"
say ""

# Leave the host as it was found: this script started the device and the daemon, so it stops
# both. A simulator left booted on someone else's Mac is the one trace this would otherwise
# leave behind.
run trail-device-stop "$TRAIL" devices stop "$DEVICE"
run trail-daemon-stop "$TRAIL" daemon stop
say ""
finish
