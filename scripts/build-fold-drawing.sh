#!/usr/bin/env bash
# Builds the Swift library that draws foldables in 3D for the Rust daemon and puts it beside the
# daemon's binary: build-fold-drawing.sh [debug|release]
set -euo pipefail

CONFIGURATION="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGE="$ROOT/rust/swift/TrailFoldDrawing"

LIBRARY="$ROOT/rust/target/$CONFIGURATION/libTrailFoldDrawing.dylib"
# Each CI run starts without Swift's own build folder: there, the library the cache brought stays while what it is
# made of is the same. Never for what ships.
INPUTS=""
if [[ "${CI:-}" == true && "$CONFIGURATION" == debug ]]; then
  INPUTS="$(cd "$ROOT" && { xcodebuild -version; echo "${MACOSX_DEPLOYMENT_TARGET:-}"; git ls-files -s -- \
    rust/swift/TrailFoldDrawing Package.swift Package.resolved Sources/Media Sources/Core scripts/build-fold-drawing.sh; })"
  if [[ -f "$LIBRARY" && -f "$LIBRARY.inputs" && "$INPUTS" == "$(cat "$LIBRARY.inputs")" ]]; then
    echo "$LIBRARY"
    exit
  fi
fi

swift build --package-path "$PACKAGE" --configuration "$CONFIGURATION" --product TrailFoldDrawing
BIN="$(swift build --package-path "$PACKAGE" --configuration "$CONFIGURATION" --show-bin-path)"
mkdir -p "$ROOT/rust/target/$CONFIGURATION"
install -m 755 "$BIN/libTrailFoldDrawing.dylib" "$LIBRARY"
if [[ -n "$INPUTS" ]]; then echo "$INPUTS" > "$LIBRARY.inputs"; fi
echo "$LIBRARY"
