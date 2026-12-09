#!/bin/sh
set -eu

fixture_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
output_root=${1:-"$fixture_dir/.build"}
app_dir="$output_root/TrailCrashSample.app"
sdk_path=$(xcrun --sdk iphonesimulator --show-sdk-path)
architecture=$(uname -m)

mkdir -p "$app_dir"
cp "$fixture_dir/Info.plist" "$app_dir/Info.plist"
xcrun --sdk iphonesimulator swiftc \
    -parse-as-library \
    -Onone -g \
    -target "$architecture-apple-ios17.0-simulator" \
    -sdk "$sdk_path" \
    "$fixture_dir/TrailCrashSampleApp.swift" \
    -o "$app_dir/TrailCrashSample"
codesign --force --sign - --timestamp=none "$app_dir"
printf '%s\n' "$app_dir"
