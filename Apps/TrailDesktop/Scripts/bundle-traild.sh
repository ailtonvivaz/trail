#!/usr/bin/env bash
set -euo pipefail

APP_ROOT="${SRCROOT:?SRCROOT is required}"
PACKAGE_ROOT="$(cd "$APP_ROOT/../.." && pwd)"
DESTINATION_DIR="${TARGET_BUILD_DIR:?TARGET_BUILD_DIR is required}/${EXECUTABLE_FOLDER_PATH:?EXECUTABLE_FOLDER_PATH is required}"

# The daemon and the CLI both travel inside the app. The CLI is how a person who installed the
# DMG reaches Trail from a terminal and how an agent reaches the MCP server (`mcp` subcommand),
# both by absolute path into the bundle — there is no brew or npm channel.
#
# `<product>:<name inside the bundle>`. The CLI ships as `trail` while the Node Trail is
# still installed on the machines that will try this one: same name, different program, and the
# person running it from a terminal should never have to wonder which answered. The SwiftPM
# product keeps its own name; this is the shipped name, and it is temporary.
HELPERS=(traild:traild trail:trail)
# With TRAIL_RUST_TRAILD (a build setting: the path of a Rust `traild`), the app ships that daemon as
# `traild` instead of the Swift one. The app and the CLI start `traild` either way.
RUST_TRAILD="${TRAIL_RUST_TRAILD:-}"
if [[ -n "$RUST_TRAILD" ]]; then
  if [[ ! -x "$RUST_TRAILD" ]]; then
    echo "TRAIL_RUST_TRAILD is not an executable: $RUST_TRAILD" >&2
    exit 1
  fi
  HELPERS=(trail:trail)
fi

# Xcode built both products (package `Executables`) as dependencies of the Desktop target. They link
# TrailKit.framework, which the Desktop target embeds in Contents/Frameworks; their rpath
# (`@executable_path/../Frameworks`, Executables/Package.swift) finds it from Contents/MacOS.
BIN_DIRECTORY="${BUILT_PRODUCTS_DIR:?BUILT_PRODUCTS_DIR is required}"

mkdir -p "$DESTINATION_DIR"
# A helper whose name differs from the app's executable only by case is the SAME FILE on a
# case-insensitive volume, which APFS is by default. `trail` beside an executable named
# `Trail` overwrote the app and nothing complained: the file existed, it was executable, it
# signed, and the app simply ran the CLI. The executable is named TrailDesktop; this refuses the
# next spelling that collides.
APP_EXECUTABLE="${EXECUTABLE_NAME:?EXECUTABLE_NAME is required}"
for helper in "${HELPERS[@]}"; do
  shipped="${helper##*:}"
  if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$shipped")" == "$(tr '[:upper:]' '[:lower:]' <<<"$APP_EXECUTABLE")" ]]; then
    echo "helper '$shipped' collides with the app executable '$APP_EXECUTABLE' on a" >&2
    echo "case-insensitive volume: one would overwrite the other. Rename one of them." >&2
    exit 1
  fi
done

for helper in "${HELPERS[@]}"; do
  product="${helper%%:*}"
  if [[ ! -x "$BIN_DIRECTORY/$product" ]]; then
    echo "$product was not produced at $BIN_DIRECTORY/$product" >&2
    exit 1
  fi
  install -m 755 "$BIN_DIRECTORY/$product" "$DESTINATION_DIR/${helper##*:}"
done

if [[ -n "$RUST_TRAILD" ]]; then
  install -m 755 "$RUST_TRAILD" "$DESTINATION_DIR/traild"
  # The library that draws foldables in 3D (scripts/build-fold-drawing.sh puts it beside the daemon).
  # Without it the daemon answers that the 3D model cannot be drawn.
  FOLD_DRAWING="$(dirname "$RUST_TRAILD")/libTrailFoldDrawing.dylib"
  if [[ -f "$FOLD_DRAWING" ]]; then
    FRAMEWORKS_DIR="$TARGET_BUILD_DIR/${FRAMEWORKS_FOLDER_PATH:?FRAMEWORKS_FOLDER_PATH is required}"
    mkdir -p "$FRAMEWORKS_DIR"
    install -m 755 "$FOLD_DRAWING" "$FRAMEWORKS_DIR/"
  else
    echo "warning: no libTrailFoldDrawing.dylib beside $RUST_TRAILD; foldables are not drawn in 3D" >&2
  fi
  HELPERS+=(rust:traild)
fi

# Proof the install did not land on top of the app: four distinct files, by inode.
for helper in "${HELPERS[@]}"; do
  shipped="${helper##*:}"
  if [[ "$(stat -f %i "$DESTINATION_DIR/$shipped")" == \
        "$(stat -f %i "$DESTINATION_DIR/$APP_EXECUTABLE" 2>/dev/null || echo none)" ]]; then
    echo "$shipped and the app executable are the same file" >&2
    exit 1
  fi
done

# SwiftPM resource bundles (e.g. Trail_TrailIOSSimulatorTools.bundle). Inside the app, traild's
# Bundle.main is Trail.app, so `Bundle.module` resolves them from Contents/Resources; the
# build-directory fallback is not reliable (it moved with the SwiftPM 6.4 `.build/out` layout and
# never exists on another machine). Missing bundles make traild trap at first resource access.
RESOURCES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?UNLOCALIZED_RESOURCES_FOLDER_PATH is required}"
mkdir -p "$RESOURCES_DIR"
shopt -s nullglob
for bundle in "$BIN_DIRECTORY"/*.bundle; do
  rsync -a --delete "$bundle" "$RESOURCES_DIR/"
done
shopt -u nullglob
if [[ ! -d "$RESOURCES_DIR/Trail_TrailIOSSimulatorTools.bundle" ]]; then
  echo "Trail_TrailIOSSimulatorTools.bundle was not copied into $RESOURCES_DIR" >&2
  exit 1
fi

# Native sources. Trail builds the iOS hooks and the Android Runner on the machine that runs them,
# so a shipped traild has to find the sources on a Mac that is not the author's. It used to derive
# them from `#filePath`, baked at compile time, so the binary in the DMG pointed into the author's
# worktree and the folder never travelled — invisible until something actually needed them,
# because both are lazy.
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
  # TrailKit.framework in a process with no Team ID: the helpers carry disable-library-validation,
  # exactly as the app does (Entitlements/*.Debug.entitlements). Release (Developer ID, one Team ID
  # for the framework and the executables) needs no exception. Both carry the camera entitlement:
  # `traild` is the process that captures.
  SIGN_FLAGS=(--timestamp=none --options runtime --entitlements "$APP_ROOT/Entitlements/TrailHelper.Debug.entitlements")
  if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
    SIGN_FLAGS=(--timestamp --options runtime --entitlements "$APP_ROOT/Entitlements/TrailHelper.entitlements")
  fi
  for helper in "${HELPERS[@]}"; do
    /usr/bin/codesign \
      --force \
      --sign "$SIGNING_IDENTITY" \
      "${SIGN_FLAGS[@]}" \
      "$DESTINATION_DIR/${helper##*:}"
  done
fi
