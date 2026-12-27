#!/bin/bash
# blind.sh <folder with candidate SVGs> <empty out folder>
# Sheets for a blind reading: candidates shuffled and numbered at 34 and 16 pt, and the icons Trail already has.
# key.txt says which number is which: it stays with you, never with the reader.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$2/reader"; out=$(cd "$2" && pwd -P); work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
bash "$here/build.sh" "$1" "$work"
printf '%s\n' "$1"/*.svg | sort -R > "$work/candidates"
new=()
while IFS= read -r file; do
  name=${file##*/}
  new+=("${name%.svg}")
done < "$work/candidates"
# Use the symbols the generator actually included, skipping candidates already on the first sheet.
old=()
for symbol in "$work/Apple/Symbols.xcassets"/trail.*.symbolset; do
  name=${symbol##*/trail.}
  name=${name%.symbolset}
  [[ -f "$1/$name.svg" ]] || old+=("$name")
done
"$work/render" sheet "$work/Icons.bundle" "$out/reader/candidates.png" 34 6 "${new[@]}"
"$work/render" sheet "$work/Icons.bundle" "$out/reader/candidates-small.png" 16 12 "${new[@]}"
"$work/render" sheet "$work/Icons.bundle" "$out/reader/existing.png" 28 12 "${old[@]}"
{ echo candidates; printf '%s\n' "${new[@]}" | cat -n; echo existing; printf '%s\n' "${old[@]}" | cat -n; } > "$out/key.txt"
echo "reader: $out/reader · key: $out/key.txt"
