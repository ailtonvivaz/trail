#!/bin/bash
# preview.sh <folder with candidate SVGs> <out.png> <SF Symbol for the same idea> <neighbor,neighbor…>
# One row per candidate: large · the SF Symbol and ours at the same size · in a bar between its neighbors, light and dark ·
# weights · color modes. A neighbor is one of Trail's icons (usb) or a system symbol with "sf:" (sf:ellipsis); the icons marked data-system
# are not SF Symbols, so use the system's.
# Then the size of each candidate against the SF Symbol. Opens no window.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
bash "$here/build.sh" "$1" "$work"
names=(); for file in "$1"/*.svg; do names+=("$(basename "$file" .svg)"); done
"$work/render" preview "$work/Icons.bundle" "$2" "$3" "$4" "${names[@]}"
"$work/render" measure "$work/Icons.bundle" "${names[@]/#/$3=}"
