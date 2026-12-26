#!/usr/bin/env bash
set -euo pipefail

APP_ROOT="${SRCROOT:?SRCROOT is required}"
PACKAGE_ROOT="$(cd "$APP_ROOT/../.." && pwd)"
DESTINATION_DIR="${TARGET_BUILD_DIR:?TARGET_BUILD_DIR is required}/${EXECUTABLE_FOLDER_PATH:?EXECUTABLE_FOLDER_PATH is required}"

# The daemon and the CLI both travel inside the app. The CLI is how a person who installed the
# DMG reaches Trail from a terminal and how an agent reaches the MCP server (`mcp` subcommand),
# both by absolute path into the bundle — there is no brew or npm channel.
HELPERS=(traild trail)

# scripts/build-rust.sh built both (script/build.sh and package-dmg.sh run it; building in Xcode alone
# copies what is there), with the library that draws foldables in 3D beside them.
RUST_CONFIGURATION=debug
[[ "${CONFIGURATION:-Debug}" == "Release" ]] && RUST_CONFIGURATION=release
BIN_DIRECTORY="$PACKAGE_ROOT/rust/target/$RUST_CONFIGURATION"
FOLD_DRAWING=libTrailFoldDrawing.dylib
for product in "${HELPERS[@]}" "$FOLD_DRAWING"; do
  if [[ ! -f "$BIN_DIRECTORY/$product" ]]; then
    echo "$product is not in $BIN_DIRECTORY: run scripts/build-rust.sh $RUST_CONFIGURATION" >&2
    exit 1
  fi
done

mkdir -p "$DESTINATION_DIR"
# A helper whose name differs from the app's executable only by case is the SAME FILE on a
# case-insensitive volume, which APFS is by default. `trail` beside an executable named
# `Trail` overwrote the app and nothing complained: the file existed, it was executable, it
# signed, and the app simply ran the CLI. The executable is named TrailDesktop; this refuses the
# next spelling that collides.
APP_EXECUTABLE="${EXECUTABLE_NAME:?EXECUTABLE_NAME is required}"
for helper in "${HELPERS[@]}"; do
  if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$helper")" == "$(tr '[:upper:]' '[:lower:]' <<<"$APP_EXECUTABLE")" ]]; then
    echo "helper '$helper' collides with the app executable '$APP_EXECUTABLE' on a" >&2
    echo "case-insensitive volume: one would overwrite the other. Rename one of them." >&2
    exit 1
  fi
done

FRAMEWORKS_DIR="$TARGET_BUILD_DIR/${FRAMEWORKS_FOLDER_PATH:?FRAMEWORKS_FOLDER_PATH is required}"
mkdir -p "$FRAMEWORKS_DIR"
for helper in "${HELPERS[@]}"; do
  install -m 755 "$BIN_DIRECTORY/$helper" "$DESTINATION_DIR/$helper"
done
install -m 755 "$BIN_DIRECTORY/$FOLD_DRAWING" "$FRAMEWORKS_DIR/$FOLD_DRAWING"
if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  # Locals out, exports kept (the daemon finds the library's functions by name). The symbols are in the
  # .dSYM beside each binary.
  for binary in "$DESTINATION_DIR/traild" "$DESTINATION_DIR/trail" "$FRAMEWORKS_DIR/$FOLD_DRAWING"; do
    /usr/bin/strip -x "$binary"
  done
fi

# Proof the install did not land on top of the app: three distinct files, by inode.
for helper in "${HELPERS[@]}"; do
  if [[ "$(stat -f %i "$DESTINATION_DIR/$helper")" == \
        "$(stat -f %i "$DESTINATION_DIR/$APP_EXECUTABLE" 2>/dev/null || echo none)" ]]; then
    echo "$helper and the app executable are the same file" >&2
    exit 1
  fi
done

RESOURCES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?UNLOCALIZED_RESOURCES_FOLDER_PATH is required}"
mkdir -p "$RESOURCES_DIR"

# The licenses of the crates inside `trail` and `traild` travel with them.
install -m 644 "$PACKAGE_ROOT/rust/THIRD_PARTY_LICENSES.txt" "$RESOURCES_DIR/TRAIL-RUST-LICENSES.txt"

# Native sources. Trail builds the iOS hooks and the Android Runner on the machine that runs them,
# so a shipped traild has to find the sources on a Mac that is not the author's.
for runner in ios android; do
  if [[ ! -d "$PACKAGE_ROOT/$runner" ]]; then
    echo "$runner is missing from $PACKAGE_ROOT" >&2
    exit 1
  fi
  mkdir -p "$RESOURCES_DIR/runners"
  # Sources only. A developer's Gradle and Xcode output sits inside these trees and is 9.7 MB of
  # the Android Runner's 11 MB — it travels to every user, and notarization reports its zip
  # caches as archives it could not unpack. These are built on the machine that runs them, so
  # none of this output is the one that will be used.
  # `--delete-excluded`, not just `--delete`: an excluded path is protected from deletion by
  # default, so output copied by an earlier build stays in the bundle forever and the exclude
  # list looks like it does nothing.
  rsync -a --delete --delete-excluded \
    --exclude 'build/' \
    --exclude '.gradle/' \
    --exclude 'local.properties' \
    --exclude 'DerivedData/' \
    --exclude '*.xcuserdatad' \
    "$PACKAGE_ROOT/$runner" "$RESOURCES_DIR/runners/"
done
# The Android Runner is the exception: traild never builds it, it only installs a verified APK
# from `android/Artifacts` (the packaged source) or from the Gradle output of a
# development tree. The sources above travel without `build/`, so the APK Gradle packaged
# (`./gradlew :app:packageRunnerArtifact`, which build_and_run.sh runs) is copied in on its own;
# without it no bundled app can mirror an Emulator ("No usable packaged ... Android Runner APK").
ANDROID_ARTIFACTS="$PACKAGE_ROOT/android/app/build/trail-artifacts"
if compgen -G "$ANDROID_ARTIFACTS/*.manifest.json" >/dev/null; then
  mkdir -p "$RESOURCES_DIR/runners/android/Artifacts"
  rsync -a --delete "$ANDROID_ARTIFACTS/" "$RESOURCES_DIR/runners/android/Artifacts/"
elif [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  echo "no packaged Android Runner at $ANDROID_ARTIFACTS: run ./gradlew :app:packageRunnerArtifact" >&2
  exit 1
else
  echo "warning: no packaged Android Runner at $ANDROID_ARTIFACTS; this build cannot mirror an Emulator" >&2
fi
if [[ ! -f "$RESOURCES_DIR/runners/ios/TrailHooks/TrailHooks.m" ]]; then
  echo "the iOS hook sources were not copied into $RESOURCES_DIR/runners/ios" >&2
  exit 1
fi

if [[ "${CODE_SIGNING_ALLOWED:-NO}" == "YES" ]]; then
  SIGNING_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
  # Notarization rejects a Mach-O without the hardened runtime or without a secure timestamp,
  # and these two are Mach-Os the app carries in Contents/MacOS. Ad-hoc Debug signing uses
  # `--timestamp=none`: the timestamp costs a round trip to Apple on every incremental build and
  # buys nothing for a binary that will never leave this Mac.
  # Debug signs ad-hoc under the hardened runtime, and library validation refuses an ad-hoc
  # library in a process with no Team ID: the helpers carry disable-library-validation,
  # exactly as the app does (Entitlements/*.Debug.entitlements). Release (Developer ID, one Team ID
  # for the libraries and the executables) needs no exception. Both carry the camera entitlement:
  # `traild` is the process that captures.
  SIGN_FLAGS=(--timestamp=none --options runtime --entitlements "$APP_ROOT/Entitlements/TrailHelper.Debug.entitlements")
  if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
    SIGN_FLAGS=(--timestamp --options runtime --entitlements "$APP_ROOT/Entitlements/TrailHelper.entitlements")
  fi
  # The library first: `traild` loads it, and the app's seal covers all three.
  LIBRARY_SIGN_FLAGS=(--timestamp=none --options runtime)
  [[ "${CONFIGURATION:-Debug}" == "Release" ]] && LIBRARY_SIGN_FLAGS=(--timestamp --options runtime)
  /usr/bin/codesign --force --sign "$SIGNING_IDENTITY" "${LIBRARY_SIGN_FLAGS[@]}" "$FRAMEWORKS_DIR/$FOLD_DRAWING"
  for helper in "${HELPERS[@]}"; do
    /usr/bin/codesign \
      --force \
      --sign "$SIGNING_IDENTITY" \
      "${SIGN_FLAGS[@]}" \
      "$DESTINATION_DIR/$helper"
  done
fi
