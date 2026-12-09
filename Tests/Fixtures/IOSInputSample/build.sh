#!/bin/sh
set -eu

fixture_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
output_root=${1:-"$fixture_dir/.build"}
app_dir="$output_root/TrailInputSample.app"
sdk_path=$(xcrun --sdk iphonesimulator --show-sdk-path)
architecture=$(uname -m)

mkdir -p "$app_dir"
cp "$fixture_dir/Info.plist" "$app_dir/Info.plist"
xcrun --sdk iphonesimulator swiftc \
    -parse-as-library \
    -O \
    -target "$architecture-apple-ios17.0-simulator" \
    -sdk "$sdk_path" \
    "$fixture_dir/TrailInputSampleApp.swift" \
    -lsqlite3 \
    -o "$app_dir/TrailInputSample"
codesign --force --sign - --timestamp=none "$app_dir"
printf '%s\n' "$app_dir"
