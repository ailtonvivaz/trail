#!/usr/bin/env bash
# Assembles the CLI-only layout from a SwiftPM release build (no Xcode, no .app):
#
#   <out>/bin/trail  bin/traild      executables (rpath @executable_path/../lib)
#   <out>/bin/*.bundle               SwiftPM resource bundles, beside the executables
#   <out>/bin/runners/{ios,android}  iOS hook sources and Android Runner sources (+ packaged APK when built)
#   <out>/lib/libTrailKit.dylib      the ONE shared library both executables link
#
# Usage: scripts/assemble-cli-layout.sh [--output <dir>] [--skip-build]
#   --output     destination (default: .build/cli-layout), recreated on every run
#   --skip-build skip `swift build`, reuse Executables/.build
#
# Resource bundles sit in bin/ because SwiftPM's Bundle.module accessor looks in
# Bundle.main.resourceURL, which for a bare executable is its own folder; the absolute
# build-directory fallback is NOT relied on (it does not exist on another machine).
set -euo pipefail

NEXT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE_ROOT="$NEXT_ROOT"
OUTPUT="$NEXT_ROOT/.build/cli-layout"
BUILD=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) OUTPUT="${2:?--output needs a directory}"; shift 2 ;;
    --skip-build) BUILD=0; shift ;;
    -h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ "$BUILD" == 1 ]]; then
  swift build --package-path "$NEXT_ROOT/Executables" -c release --arch arm64
fi
BIN_PATH="$(swift build --package-path "$NEXT_ROOT/Executables" -c release --arch arm64 --show-bin-path)"

for product in trail traild; do
  [[ -x "$BIN_PATH/$product" ]] || { echo "$product was not built at $BIN_PATH" >&2; exit 1; }
done
LIBRARY="$BIN_PATH/libTrailKit.dylib"
[[ -f "$LIBRARY" ]] || { echo "libTrailKit.dylib was not built at $BIN_PATH" >&2; exit 1; }

rm -rf "$OUTPUT"
mkdir -p "$OUTPUT/bin" "$OUTPUT/lib"
install -m 755 "$BIN_PATH/trail" "$BIN_PATH/traild" "$OUTPUT/bin/"
install -m 755 "$LIBRARY" "$OUTPUT/lib/"

# Every SwiftPM resource bundle (*.bundle, *.resources) the build produced.
shopt -s nullglob
BUNDLES=("$BIN_PATH"/*.bundle "$BIN_PATH"/*.resources)
shopt -u nullglob
for bundle in "${BUNDLES[@]}"; do
  rsync -a "$bundle" "$OUTPUT/bin/"
done
if [[ ! -d "$OUTPUT/bin/Trail_TrailIOSSimulatorTools.bundle" ]]; then
  echo "Trail_TrailIOSSimulatorTools.bundle was not found in $BIN_PATH" >&2
  exit 1
fi

# iOS hook and Android Runner sources, and the packaged Android APK (same exclusions as bundle-traild.sh).
for runner in ios android; do
  if [[ -d "$PACKAGE_ROOT/$runner" ]]; then
    mkdir -p "$OUTPUT/bin/runners"
    rsync -a --delete-excluded \
      --exclude 'build/' --exclude '.gradle/' --exclude 'local.properties' \
      --exclude 'DerivedData/' --exclude '*.xcuserdatad' \
      "$PACKAGE_ROOT/$runner" "$OUTPUT/bin/runners/"
  fi
done
ARTIFACTS="$PACKAGE_ROOT/android/app/build/trail-artifacts"
if compgen -G "$ARTIFACTS/*.manifest.json" >/dev/null; then
  mkdir -p "$OUTPUT/bin/runners/android/Artifacts"
  rsync -a "$ARTIFACTS/" "$OUTPUT/bin/runners/android/Artifacts/"
else
  echo "warning: no packaged Android Runner at $ARTIFACTS; this layout cannot mirror an Emulator" >&2
fi

# The rpath must reach lib/ and the library must be loaded through it.
if ! otool -l "$OUTPUT/bin/trail" | grep -q '@executable_path/../lib'; then
  echo "bin/trail has no LC_RPATH @executable_path/../lib" >&2; exit 1
fi
for exe in trail traild; do
  if ! otool -L "$OUTPUT/bin/$exe" | grep -q '@rpath/libTrailKit.dylib'; then
    echo "bin/$exe does not link @rpath/libTrailKit.dylib" >&2; exit 1
  fi
done

# Ad-hoc signature so a copy that lost its signature (rsync, download) still runs on arm64.
codesign -s - -f "$OUTPUT/lib/libTrailKit.dylib" "$OUTPUT/bin/trail" "$OUTPUT/bin/traild" 2>/dev/null

echo "CLI layout at $OUTPUT"
