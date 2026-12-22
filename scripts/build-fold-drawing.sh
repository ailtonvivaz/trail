#!/usr/bin/env bash
# Builds the Swift library that draws foldables in 3D for the Rust daemon and puts it beside the
# daemon's binary: build-fold-drawing.sh [debug|release]
set -euo pipefail

CONFIGURATION="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGE="$ROOT/rust/swift/TrailFoldDrawing"

swift build --package-path "$PACKAGE" --configuration "$CONFIGURATION" --product TrailFoldDrawing
BIN="$(swift build --package-path "$PACKAGE" --configuration "$CONFIGURATION" --show-bin-path)"
mkdir -p "$ROOT/rust/target/$CONFIGURATION"
install -m 755 "$BIN/libTrailFoldDrawing.dylib" "$ROOT/rust/target/$CONFIGURATION/"
echo "$ROOT/rust/target/$CONFIGURATION/libTrailFoldDrawing.dylib"
