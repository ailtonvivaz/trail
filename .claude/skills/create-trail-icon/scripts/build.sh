#!/bin/bash
# build.sh <folder with candidate SVGs> <work folder>
# Runs Design/Icons plus the candidates through the repo's own generator, in the work folder, and compiles the SF Symbols
# into <work folder>/Icons.bundle and the drawing tool into <work folder>/render. The repo does not change.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P); root=$(git -C "$here" rev-parse --show-toplevel); from=$(cd "$1" && pwd -P); work=$(cd "$2" && pwd -P)
ls "$from"/*.svg >/dev/null
mkdir -p "$work/scripts" "$work/Design/Icons" "$work/Icons.bundle/Contents/Resources"
cp "$root/scripts/generate-icons.swift" "$work/scripts/"
cp "$root"/Design/Icons/*.svg "$work/Design/Icons/"
cp "$from"/*.svg "$work/Design/Icons/"
swiftc -O "$here/render.swift" -o "$work/render" & compiler=$!
swift "$work/scripts/generate-icons.swift"
xcrun actool "$work/Design/Icons/Generated/Apple/Symbols.xcassets" --compile "$work/Icons.bundle/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --output-format human-readable-text > "$work/actool.txt" 2>&1 || { cat "$work/actool.txt"; exit 1; }
grep -iE 'error|warning' "$work/actool.txt" || true
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.trail.icons.%s</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>' "$$" > "$work/Icons.bundle/Contents/Info.plist"
wait "$compiler"
