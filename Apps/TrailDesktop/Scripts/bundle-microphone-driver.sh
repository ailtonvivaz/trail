#!/usr/bin/env bash
set -euo pipefail

# Trail Microphone, the virtual audio device simulators read for simulated microphone input, travels
# built and signed inside the app (Contents/Library/Audio). `trail microphone driver install` copies
# this bundle to /Library/Audio/Plug-Ins/HAL after checking its signature, so the person installing
# it needs neither a compiler nor a driver signed on their own Mac. A Release build signs it with the
# Developer ID, hardened runtime and a timestamp, and notarization covers it with the rest of the app.

APP_ROOT="${SRCROOT:?SRCROOT is required}"
PACKAGE_ROOT="$(cd "$APP_ROOT/../.." && pwd)"
SOURCE_DIR="$PACKAGE_ROOT/ios/TrailMicrophone"
CONTENTS_DIR="${TARGET_BUILD_DIR:?TARGET_BUILD_DIR is required}/${CONTENTS_FOLDER_PATH:?CONTENTS_FOLDER_PATH is required}"
DRIVER="$CONTENTS_DIR/Library/Audio/TrailMicrophone.driver"

for file in TrailMicrophone.c Info.plist; do
  [[ -f "$SOURCE_DIR/$file" ]] || { echo "$file is missing from $SOURCE_DIR" >&2; exit 1; }
done

rm -rf "$DRIVER"
mkdir -p "$DRIVER/Contents/MacOS" "$DRIVER/Contents/Resources"
cp "$SOURCE_DIR/Info.plist" "$DRIVER/Contents/Info.plist"

# The version the daemon compares with the installed driver: SHA-256 over each source's name, a NUL
# and its bytes, in this order. TrailMicrophoneDriver computes the same value from the sources, so a
# driver built here and one built by a development daemon agree when the sources do.
{
  printf 'TrailMicrophone.c\0'; cat "$SOURCE_DIR/TrailMicrophone.c"
  printf 'Info.plist\0'; cat "$SOURCE_DIR/Info.plist"
} | /usr/bin/shasum -a 256 | awk '{ printf "%s", $1 }' >"$DRIVER/Contents/Resources/TrailSourceVersion"

ARCH_FLAGS=()
for arch in ${ARCHS:-arm64}; do
  ARCH_FLAGS+=(-arch "$arch")
done
/usr/bin/xcrun --sdk macosx clang \
  -std=c17 -O2 -Wall -Werror -fblocks -bundle -fvisibility=hidden \
  -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:?MACOSX_DEPLOYMENT_TARGET is required}" \
  "${ARCH_FLAGS[@]}" \
  "$SOURCE_DIR/TrailMicrophone.c" \
  -framework CoreAudio -framework CoreFoundation \
  -o "$DRIVER/Contents/MacOS/TrailMicrophone"

# Without app signing (a build with CODE_SIGNING_ALLOWED=NO) the driver is still signed ad hoc:
# Core Audio does not load unsigned code on Apple silicon.
SIGNING_IDENTITY="-"
SIGN_FLAGS=(--timestamp=none --options runtime)
if [[ "${CODE_SIGNING_ALLOWED:-NO}" == "YES" ]]; then
  SIGNING_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
  if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
    SIGN_FLAGS=(--timestamp --options runtime)
  fi
fi
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" "${SIGN_FLAGS[@]}" "$DRIVER"
/usr/bin/codesign --verify --strict "$DRIVER"
