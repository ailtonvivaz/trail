#!/usr/bin/env bash
#
# Builds Trail.app for release, signs it with a Developer ID, puts it in a DMG, notarizes the
# DMG and staples the ticket to it. The result is a file someone else can download and open.
#
# Why each step is here, so none of them is dropped as ceremony:
#
#   * Developer ID, not ad-hoc. The Debug build signs with `-`, which only runs on this Mac.
#   * Hardened runtime and a secure timestamp on every Mach-O, including the two helpers the app
#     carries in Contents/MacOS. Notarization rejects a binary missing either, and the rejection
#     arrives minutes later from Apple instead of at build time.
#   * Notarize the DMG, not the app, and staple the DMG. A stapled DMG opens on a Mac that is
#     offline or behind a proxy; an unstapled one asks Gatekeeper to phone home.
#
# Notarization credentials come from one of two places, checked in this order:
#
#   1. An App Store Connect API key, for CI where no account is logged in:
#        APPLE_API_KEY_PATH  path to the AuthKey_XXXX.p8 file
#        APPLE_API_KEY_ID    the key id
#        APPLE_API_ISSUER    the issuer id
#      (or --api-key <p8> --api-key-id <id> --api-issuer <id>). All three or none.
#   2. A keychain profile, created once on a developer Mac:
#        xcrun notarytool store-credentials trail-notary \
#          --key <AuthKey_XXXX.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>
#
# Signing identity and team: TRAIL_SIGNING_IDENTITY and TRAIL_DEVELOPMENT_TEAM (or --identity and
# --team). The team falls back to the one in the identity's name, "Developer ID Application: Name (TEAMID)".
#
# Next to the DMG the script writes `<dmg>.sha256` (the line `shasum -c` reads) and the dSYMs zip.
#
# Usage: scripts/package-dmg.sh [--profile <keychain profile>] [--identity <signing identity>]
#                               [--team <team id>] [--api-key <p8> --api-key-id <id> --api-issuer <id>]
#                               [--output <dmg path>] [--skip-notarize]
set -euo pipefail

APP_NAME="Trail"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT_DIR/TrailDesktop.xcodeproj"

NOTARY_PROFILE="trail-notary"
SIGNING_IDENTITY="${TRAIL_SIGNING_IDENTITY:-Developer ID Application}"
DEVELOPMENT_TEAM="${TRAIL_DEVELOPMENT_TEAM:-}"
API_KEY_PATH="${APPLE_API_KEY_PATH:-}"
API_KEY_ID="${APPLE_API_KEY_ID:-}"
API_ISSUER="${APPLE_API_ISSUER:-}"
OUTPUT_DMG=""
SKIP_NOTARIZE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) NOTARY_PROFILE="$2"; shift 2 ;;
    --identity) SIGNING_IDENTITY="$2"; shift 2 ;;
    --team) DEVELOPMENT_TEAM="$2"; shift 2 ;;
    --api-key) API_KEY_PATH="$2"; shift 2 ;;
    --api-key-id) API_KEY_ID="$2"; shift 2 ;;
    --api-issuer) API_ISSUER="$2"; shift 2 ;;
    --output) OUTPUT_DMG="$2"; shift 2 ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$1"; }

# The checksum belongs to the final bytes: stapling rewrites the DMG, so this runs last. The file
# holds `<hash>  <name>`, which `shasum -a 256 -c` reads from the DMG's folder, and which the Homebrew
# cask takes its sha256 from.
write_checksum() {
  (cd "$(dirname "$1")" && /usr/bin/shasum -a 256 "$(basename "$1")" >"$(basename "$1").sha256")
  cat "$1.sha256"
}

# Fail before a long build rather than after it: a missing identity or credential is the usual
# reason this script is run twice.
say "Checking what signing needs"
identities="$(/usr/bin/security find-identity -v -p codesigning)"
case "$identities" in
  *"$SIGNING_IDENTITY"*) ;;
  *)
    echo "No '$SIGNING_IDENTITY' identity in the keychain." >&2
    exit 1
    ;;
esac
if [[ -z "$DEVELOPMENT_TEAM" ]]; then
  # "Developer ID Application: Name (TEAMID)": the team is the last parenthesised group of the
  # identities that match. More than one team is ambiguous (codesign could pick another): refuse.
  teams="$(grep -F -- "$SIGNING_IDENTITY" <<<"$identities" \
    | sed -n 's/.*(\([A-Z0-9]\{10\}\))".*/\1/p' | sort -u)"
  if [[ "$(grep -c . <<<"$teams")" -gt 1 ]]; then
    echo "'$SIGNING_IDENTITY' matches more than one team ($(tr '\n' ' ' <<<"$teams")): set TRAIL_DEVELOPMENT_TEAM or pass --team, and a full --identity." >&2
    exit 1
  fi
  DEVELOPMENT_TEAM="$teams"
fi
[[ -n "$DEVELOPMENT_TEAM" ]] || {
  echo "No team id: set TRAIL_DEVELOPMENT_TEAM or pass --team." >&2
  exit 1
}

# `NOTARY_ARGS` is what every notarytool call below receives, so the build, the submit and the
# history probe can never disagree about the credential.
NOTARY_ARGS=()
# A shell that exports one of these for another tool must not break a build that skips notarization.
if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
  :
elif [[ -n "$API_KEY_PATH$API_KEY_ID$API_ISSUER" ]]; then
  [[ -n "$API_KEY_PATH" && -n "$API_KEY_ID" && -n "$API_ISSUER" ]] || {
    echo "API key notarization needs APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER together." >&2
    exit 1
  }
  [[ -f "$API_KEY_PATH" ]] || { echo "No API key file at $API_KEY_PATH" >&2; exit 1; }
  NOTARY_ARGS=(--key "$API_KEY_PATH" --key-id "$API_KEY_ID" --issuer "$API_ISSUER")
else
  NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
fi
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  # Two tries, stderr kept: a brief Apple 5xx must not read as a bad credential.
  probe_log="$(mktemp)"
  xcrun notarytool history "${NOTARY_ARGS[@]}" >/dev/null 2>"$probe_log" \
    || { sleep 5; xcrun notarytool history "${NOTARY_ARGS[@]}" >/dev/null 2>"$probe_log"; } || {
    cat "$probe_log" >&2
    echo "notarytool failed (${NOTARY_ARGS[0]}); if the error above is not about credentials, retry." >&2
    echo "Give it an API key (APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER) or create a" >&2
    echo "keychain profile:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE \\" >&2
    echo "    --key <AuthKey_XXXX.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>" >&2
    exit 1
  }
fi

XCODEBUILD_ARGS=(
  -project "$PROJECT"
  -scheme TrailDesktop
  -configuration Release
  CODE_SIGN_STYLE=Manual
  CODE_SIGN_IDENTITY="$SIGNING_IDENTITY"
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM"
  OTHER_CODE_SIGN_FLAGS=--timestamp
  # Xcode injects `com.apple.security.get-task-allow` — the entitlement that lets a debugger
  # attach — into every signed binary unless told not to, Release included. Notarization refuses
  # an archive that asks for it, naming each executable. Measured: the first submission came back
  # Invalid on Trail and on the QuickLook extension, both architectures.
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
  # A worktree's freshly generated project has no plugin/macro approval yet (the OpenAPI generator
  # is this repo's own dependency); without these, xcodebuild fails "Validate plug-in".
  -skipPackagePluginValidation
  -skipMacroValidation
  # Apple Silicon only: no one runs Trail on an Intel Mac yet. The universal
  # build compiled everything twice and doubled the binaries; an Intel DMG is built when someone
  # needs one.
  ARCHS=arm64
  ONLY_ACTIVE_ARCH=NO
  # A plain `build` never strips: Trail's executable shipped with its full symbol table (172 MB
  # of the 343 MB app, 75 MB stripped, measured on rc.16). Postprocessing strips before Xcode
  # signs, and the symbols go to dSYMs that travel beside the DMG for crash reports.
  DEPLOYMENT_POSTPROCESSING=YES
  STRIP_INSTALLED_PRODUCT=YES
  # Locals out, exports kept: TrailKit.framework must keep what traild, trail and the app import.
  # Without it the framework shipped with 80,590 local symbols (+7 MB).
  STRIP_STYLE=non-global
  # Optimize for size: app 89 -> 75 MB, TrailKit 77 -> 64 MB; `trail --version`, `devices list`
  # and `doctor` measured the same. CPU-heavy daemon paths (large perception trees) not benchmarked yet.
  SWIFT_OPTIMIZATION_LEVEL=-Osize
  DEBUG_INFORMATION_FORMAT=dwarf-with-dsym
)

# A rehearsal build can point Sparkle at its own feed and test key without touching project.yml
# (the official values live there): TRAIL_SPARKLE_FEED_URL / TRAIL_SPARKLE_PUBLIC_KEY in the environment.
[[ -n "${TRAIL_SPARKLE_FEED_URL:-}" ]] && XCODEBUILD_ARGS+=(TRAIL_SPARKLE_FEED_URL="$TRAIL_SPARKLE_FEED_URL")
[[ -n "${TRAIL_SPARKLE_PUBLIC_KEY:-}" ]] && XCODEBUILD_ARGS+=(TRAIL_SPARKLE_PUBLIC_KEY="$TRAIL_SPARKLE_PUBLIC_KEY")

# The physical iPhone adapter exists only when the Rust library is on disk (Package.swift checks for
# it), so a fresh worktree silently packages a daemon without iPhones: rc.14 shipped that way. The
# Release app is arm64 only, and the host-only library is arm64 on an Apple Silicon Mac.
[[ "$(uname -m)" == "arm64" ]] || { echo "package the arm64 DMG on an Apple Silicon Mac" >&2; exit 1; }
say "Building the physical iPhone library (arm64)"
"$ROOT_DIR/../../scripts/build-trail-idevice.sh"

# bundle-traild.sh copies the Android Runner APK Gradle packaged and refuses a Release without one;
# a leftover APK from an older checkout would ship a stale Runner. Package it from these sources.
say "Packaging the Android Runner"
(cd "$ROOT_DIR/../../android" && ./gradlew :app:packageRunnerArtifact)

say "Generating the Xcode project"
"$ROOT_DIR/Scripts/generate-project.sh"

say "Building $APP_NAME (Release, Developer ID)"
xcodebuild "${XCODEBUILD_ARGS[@]}" build

BUILD_SETTINGS="$(xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildSettings)"
TARGET_BUILD_DIR="$(awk -F ' = ' '/^[[:space:]]*TARGET_BUILD_DIR = / { print $2; exit }' <<<"$BUILD_SETTINGS")"
MARKETING_VERSION="$(awk -F ' = ' '/^[[:space:]]*MARKETING_VERSION = / { print $2; exit }' <<<"$BUILD_SETTINGS")"
APP_BUNDLE="$TARGET_BUILD_DIR/$APP_NAME.app"
[[ -d "$APP_BUNDLE" ]] || { echo "No app bundle at $APP_BUNDLE" >&2; exit 1; }

# The daemon and the CLI are what make the bundle useful on another Mac: a DMG without the CLI
# leaves an agent with no way in.
say "Checking the bundle carries its helpers"
for helper in traild trail; do
  [[ -x "$APP_BUNDLE/Contents/MacOS/$helper" ]] || {
    echo "$helper is missing from the app bundle" >&2
    exit 1
  }
done
# "It exists and it is executable" was true of a bundle whose app executable had been
# overwritten by the CLI: on a case-insensitive volume `trail` and an executable named
# `Trail` are one file, so the check passed on the wreckage. Compare inodes, and ask the
# app's own executable what it is.
APP_EXECUTABLE="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" \
  "$APP_BUNDLE/Contents/Info.plist")"
[[ -x "$APP_BUNDLE/Contents/MacOS/$APP_EXECUTABLE" ]] || {
  echo "the app executable '$APP_EXECUTABLE' is missing from the bundle" >&2
  exit 1
}
for helper in traild trail; do
  if [[ "$(stat -f %i "$APP_BUNDLE/Contents/MacOS/$helper")" == \
        "$(stat -f %i "$APP_BUNDLE/Contents/MacOS/$APP_EXECUTABLE")" ]]; then
    echo "$helper and the app executable '$APP_EXECUTABLE' are the same file" >&2
    exit 1
  fi
done
# The code lives ONCE, in Contents/Frameworks/TrailKit.framework (shared-framework): the app, traild
# and trail link it through @rpath. A DMG whose helpers carry their own copy is the old build coming
# back (~21 MB repeated, and singletons such as the logging bootstrap run twice).
say "Checking the shared TrailKit framework"
FRAMEWORK="$APP_BUNDLE/Contents/Frameworks/TrailKit.framework"
FRAMEWORK_BINARY="$FRAMEWORK/Versions/A/TrailKit"
[[ -d "$FRAMEWORK" && -f "$FRAMEWORK_BINARY" ]] || {
  echo "TrailKit.framework is missing from Contents/Frameworks" >&2
  exit 1
}
# Release has no TrailDesktop.debug.dylib, so the app executable itself links the framework.
for executable in "$APP_EXECUTABLE" traild trail; do
  linked="$(/usr/bin/otool -L "$APP_BUNDLE/Contents/MacOS/$executable")"
  case "$linked" in
    *"@rpath/TrailKit.framework/"*) ;;
    *)
      echo "$executable does not link @rpath/TrailKit.framework" >&2
      exit 1
      ;;
  esac
done
# No module in two places. For sentinel modules, every defined external symbol carrying the module's
# Swift mangling prefix (`$s<length><name>`) is in the framework and in none of the executables.
# Local `t` helpers the compiler outlines are fine (`-g` lists externals only). An extension the app
# declares on a framework type is the app's own code, mangled with its module (`A7Desktop`).
# dyld_info, not nm: Xcode 27's nm spent minutes on the 85 MB framework;
# dyld_info lists the same exports in under a second.
framework_symbols="$(/usr/bin/dyld_info -exports "$FRAMEWORK_BINARY")"
for module in TrailClient TrailRuntime TrailAPITypes TrailMCP; do
  prefix="\$s${#module}$module"
  grep -F -- "$prefix" <<<"$framework_symbols" >/dev/null || {
    echo "TrailKit.framework defines no $module symbol" >&2
    exit 1
  }
  for executable in "$APP_EXECUTABLE" traild trail; do
    # No `grep -q`: it exits early and pipefail would fail the check on SIGPIPE.
    duplicated="$(/usr/bin/dyld_info -exports "$APP_BUNDLE/Contents/MacOS/$executable" 2>/dev/null \
      | { grep -F -- "$prefix" || true; } | { grep -v 'A7Desktop' || true; } | head -3)"
    [[ -z "$duplicated" ]] || {
      echo "$executable carries its own copy of $module:" >&2
      echo "$duplicated" >&2
      exit 1
    }
  done
done
# The module of the physical iPhone adapter. Its name survives stripping in the Swift metadata (a
# type name like IDeviceLockdownReader does not, measured on the Release build); absent, the daemon
# lists no iPhone at all. The adapter lives in the framework now, not in traild. No `grep -q`: it
# exits early, strings takes SIGPIPE and pipefail fails the check.
/usr/bin/strings -a "$FRAMEWORK_BINARY" | grep -x TrailIOSDeviceIDevice >/dev/null || {
  echo "TrailKit was built without the physical iPhone adapter" >&2
  exit 1
}
# arm64 only, and stripped: a universal slice or a full symbol table is the old build coming back.
for binary in "$APP_BUNDLE/Contents/MacOS/$APP_EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/traild" \
  "$APP_BUNDLE/Contents/MacOS/trail" "$FRAMEWORK_BINARY"; do
  archs="$(/usr/bin/lipo -archs "$binary")"
  [[ "$archs" == "arm64" ]] || {
    echo "$(basename "$binary") carries '$archs', expected arm64 only" >&2
    exit 1
  }
done
# Stripped: local symbols are what stripping removes (exports stay, the framework needs them). Read
# from LC_DYSYMTAB, not nm: Xcode 27's nm takes minutes on the framework.
for binary in "$APP_BUNDLE/Contents/MacOS/$APP_EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/traild" \
  "$APP_BUNDLE/Contents/MacOS/trail" "$FRAMEWORK_BINARY"; do
  locals="$(/usr/bin/otool -l "$binary" | awk '/nlocalsym/ { print $2; exit }')"
  [[ -n "$locals" && "$locals" -lt 1000 ]] || {
    echo "$(basename "$binary") was not stripped (${locals:-?} local symbols)" >&2
    exit 1
  }
done
[[ -f "$APP_BUNDLE/Contents/Resources/runners/ios/TrailHooks/TrailHooks.m" ]] || {
  echo "the iOS hook sources are missing from the app bundle" >&2
  exit 1
}
# Trail Microphone ships built and signed; `trail microphone driver install` refuses a copy that is not
# signed by the same team as the daemon.
[[ -x "$APP_BUNDLE/Contents/Library/Audio/TrailMicrophone.driver/Contents/MacOS/TrailMicrophone" ]] || {
  echo "the Trail Microphone driver is missing from the app bundle" >&2
  exit 1
}

# Sparkle (in-app updates) ships its helpers signed by its own team. Xcode re-signs the framework's
# main binary on copy but not the helpers nested inside it, and notarization wants every one with
# this Developer ID, hardened runtime and a timestamp. Sparkle's documented order, inside out, then the
# app again because its seal covers the framework.
# A Release without the feed or the EdDSA public key ships with updates switched off, and the people
# who install it never hear of the next version.
for key in SUFeedURL SUPublicEDKey; do
  value="$(/usr/libexec/PlistBuddy -c "Print :$key" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
  [[ -n "${value// /}" ]] || {
    echo "Info.plist has no $key: set TRAIL_SPARKLE_FEED_URL / TRAIL_SPARKLE_PUBLIC_KEY (project.yml, Release)" >&2
    exit 1
  }
done
say "Re-signing Sparkle with the Developer ID"
SPARKLE="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
[[ -d "$SPARKLE" ]] || { echo "Sparkle.framework is missing from Contents/Frameworks" >&2; exit 1; }
sparkle_sign() { /usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --options runtime --timestamp "$@"; }
for xpc in "$SPARKLE"/Versions/B/XPCServices/*.xpc; do
  [[ -d "$xpc" ]] || continue
  # Downloader.xpc carries entitlements of its own (network client); keep them.
  sparkle_sign --preserve-metadata=entitlements "$xpc"
done
sparkle_sign "$SPARKLE/Versions/B/Autoupdate"
sparkle_sign "$SPARKLE/Versions/B/Updater.app"
sparkle_sign "$SPARKLE"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --options runtime --timestamp \
  --preserve-metadata=entitlements,requirements,flags "$APP_BUNDLE"

say "Verifying the signature before Apple does"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
# Every Mach-O that ships has to carry the hardened runtime, or notarization returns "The
# executable does not have the hardened runtime enabled" against that one file.
#
# The output is captured and then matched, never piped into `grep -q`: under `pipefail` the
# early-exiting grep sends SIGPIPE to codesign, the pipeline reports 141, and a correctly signed
# binary looks unsigned. That false negative cost a full release build.
for helper in MacOS/traild MacOS/trail Frameworks/TrailKit.framework Frameworks/Sparkle.framework \
  Frameworks/Sparkle.framework/Versions/B/Autoupdate Frameworks/Sparkle.framework/Versions/B/Updater.app \
  Library/Audio/TrailMicrophone.driver; do
  signature="$(/usr/bin/codesign -d --verbose=2 "$APP_BUNDLE/Contents/$helper" 2>&1)"
  case "$signature" in
    *"flags="*"runtime"*) ;;
    *)
      echo "$helper is signed without the hardened runtime" >&2
      exit 1
      ;;
  esac
  # Signed by this team, not left with a vendor's signature (Sparkle arrives signed by its own).
  case "$signature" in
    *"TeamIdentifier=$DEVELOPMENT_TEAM"*) ;;
    *)
      echo "$helper is not signed by team $DEVELOPMENT_TEAM" >&2
      exit 1
      ;;
  esac
done

# Apple should never be the first to tell us about an entitlement we ship. Two submissions were
# spent learning that, each one about ten minutes of queue. `get-task-allow` lets a debugger
# attach to the process and is the single most common reason a notarization comes back Invalid.
say "Checking no shipped binary asks for the debugger entitlement"
while IFS= read -r -d '' macho; do
  entitlements="$(/usr/bin/codesign -d --entitlements - --xml "$macho" 2>/dev/null || true)"
  case "$entitlements" in
    *get-task-allow*)
      echo "$macho requests com.apple.security.get-task-allow" >&2
      exit 1
      ;;
  esac
done < <(find "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/PlugIns" "$APP_BUNDLE/Contents/Library" \
  -type f -perm -u+x -print0 2>/dev/null)
entitlements="$(/usr/bin/codesign -d --entitlements - --xml "$APP_BUNDLE" 2>/dev/null || true)"
case "$entitlements" in
  *get-task-allow*)
    echo "$APP_BUNDLE requests com.apple.security.get-task-allow" >&2
    exit 1
    ;;
esac

# Native sources travel; a developer's Gradle and Xcode output must not. Notarization reports the
# zip caches under it as archives it could not unpack, and it is 9.7 MB of the 11 MB.
say "Checking no build output rode along in the native sources"
if find "$APP_BUNDLE/Contents/Resources/runners" -type d -name build -print -quit | grep -q .; then
  echo "build output is inside the bundled native sources" >&2
  exit 1
fi

if [[ -z "$OUTPUT_DMG" ]]; then
  OUTPUT_DMG="$ROOT_DIR/build/$APP_NAME-${MARKETING_VERSION:-0.0.0}.dmg"
fi
mkdir -p "$(dirname "$OUTPUT_DMG")"
rm -f "$OUTPUT_DMG"

# The symbols stripped from the executables, for symbolicating crash reports from this build.
say "Collecting the dSYMs"
OUTPUT_DSYMS="${OUTPUT_DMG%.dmg}-dSYMs.zip"
rm -f "$OUTPUT_DSYMS"
dsyms=()
for dsym in "$TARGET_BUILD_DIR"/*.dSYM; do
  [[ -d "$dsym" ]] || continue
  # swift-openapi-generator is a build tool that never ships; its dSYM is dead weight.
  [[ "$(basename "$dsym")" == swift-openapi-generator.dSYM ]] && continue
  dsyms+=("$(basename "$dsym")")
done
# The code is in the framework now: without its dSYM a crash report symbolicates to nothing.
printf '%s\n' "${dsyms[@]}" | grep -x 'TrailKit.framework.dSYM' >/dev/null || {
  echo "no TrailKit.framework.dSYM in $TARGET_BUILD_DIR" >&2
  exit 1
}
[[ ${#dsyms[@]} -gt 0 ]] || { echo "no dSYM in $TARGET_BUILD_DIR" >&2; exit 1; }
(cd "$TARGET_BUILD_DIR" && /usr/bin/zip -qry "$OUTPUT_DSYMS" "${dsyms[@]}")
echo "$OUTPUT_DSYMS (${dsyms[*]})"

say "Building the disk image"
# dmgbuild (MIT) lays the window out without opening Finder; the layout is
# in scripts/dmg-settings.py. It lives in a private venv, pinned, created on first use.
DMGBUILD_VERSION="2.0.0"
DMGBUILD_VENV="${TRAIL_DMGBUILD_VENV:-$HOME/.cache/trail-dmgbuild/venv}"
if ! "$DMGBUILD_VENV/bin/dmgbuild" --help >/dev/null 2>&1 \
  || [[ "$("$DMGBUILD_VENV/bin/python3" -c 'import importlib.metadata as m; print(m.version("dmgbuild"))' 2>/dev/null)" != "$DMGBUILD_VERSION" ]]; then
  python3 -m venv "$DMGBUILD_VENV"
  "$DMGBUILD_VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
fi
for needed in "$ROOT_DIR/Scripts/dmg-background.tiff" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"; do
  [[ -f "$needed" ]] || { echo "missing $needed (the DMG window and volume icon need it)" >&2; exit 1; }
done
"$DMGBUILD_VENV/bin/dmgbuild" \
  -s "$ROOT_DIR/Scripts/dmg-settings.py" \
  -D app="$APP_BUNDLE" \
  -D background="$ROOT_DIR/Scripts/dmg-background.tiff" \
  "$APP_NAME" \
  "$OUTPUT_DMG"

say "Signing the disk image"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp "$OUTPUT_DMG"

if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
  say "Skipping notarization, as asked"
  echo "$OUTPUT_DMG"
  write_checksum "$OUTPUT_DMG"
  echo "NOTE: Gatekeeper will quarantine this on another Mac until it is notarized."
  exit 0
fi

# `--wait` blocks until Apple answers, usually a few minutes. Without it the script would exit
# "successfully" on a DMG nobody can open yet.
say "Notarizing (this waits on Apple)"
xcrun notarytool submit "$OUTPUT_DMG" "${NOTARY_ARGS[@]}" --wait

say "Stapling the ticket"
xcrun stapler staple "$OUTPUT_DMG"
xcrun stapler validate "$OUTPUT_DMG"

# The last honest check: what Gatekeeper itself says about the app inside, not about the DMG.
say "What Gatekeeper says"
/usr/sbin/spctl --assess --type open --context context:primary-signature -vv "$OUTPUT_DMG" || true

say "Checksum"
write_checksum "$OUTPUT_DMG"

say "Done"
echo "$OUTPUT_DMG"
