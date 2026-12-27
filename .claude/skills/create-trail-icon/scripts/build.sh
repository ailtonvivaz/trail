#!/bin/bash
# build.sh <folder with candidate SVGs> <work folder>
# Runs Design/Icons plus the candidates through the repo's own generator, in the work folder, and compiles the SF Symbols
# into <work folder>/Icons.bundle and the drawing tool into <work folder>/render.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(git -C "$here" rev-parse --show-toplevel)
from=$(cd "$1" && pwd -P)
work=$(cd "$2" && pwd -P)
mkdir -p "$work/source" "$work/Icons.bundle/Contents/Resources"
cp "$root"/Design/Icons/*.svg "$work/source/"
# Include web-only candidates in the temporary catalog so the same renderer can compare them to the system symbol.
for file in "$from"/*.svg; do
  [[ -f "$file" ]] || { echo "No SVG candidates in $from" >&2; exit 1; }
  sed -E 's/[[:space:]]+data-system="[^"]*"//g' "$file" > "$work/source/${file##*/}"
done
cargo run --quiet --locked --manifest-path "$root/rust/Cargo.toml" -p trail-icons -- apple "$work/source" "$work/Apple"
xcrun actool "$work/Apple/Symbols.xcassets" --compile "$work/Icons.bundle/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --output-format human-readable-text > "$work/actool.txt" 2>&1 || { cat "$work/actool.txt"; exit 1; }
grep -iE 'error|warning' "$work/actool.txt" || true
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.trail.icons.%s</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>' "$$" > "$work/Icons.bundle/Contents/Info.plist"
swiftc -O "$here/render.swift" -o "$work/render"
