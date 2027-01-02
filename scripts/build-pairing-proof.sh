#!/usr/bin/env bash
# Builds the device's half of the nearby pairing proof (rust/crates/trail-pairing-proof-c) for the iPhone or
# the Simulator and copies the archive to a folder: build-pairing-proof.sh <folder>
# Xcode runs it before compiling Trail Mobile; PLATFORM_NAME and IPHONEOS_DEPLOYMENT_TARGET come from it.
set -euo pipefail

FOLDER="${1:?usage: $0 <folder>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${PLATFORM_NAME:-iphoneos}" in
  iphoneos) TARGET=aarch64-apple-ios ;;
  iphonesimulator) TARGET=aarch64-apple-ios-sim ;;
  *) echo "error: no pairing proof for $PLATFORM_NAME" >&2; exit 1 ;;
esac

PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required (https://rustup.rs)" >&2; exit 1; }

# A clean environment: Xcode's SDKROOT and compiler settings are the iPhone's, and cargo also compiles build
# scripts and macros for this Mac.
ENVIRONMENT=(HOME="$HOME" PATH="$PATH" IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}")
for name in DEVELOPER_DIR CARGO_HOME RUSTUP_HOME TMPDIR; do
  [[ -z "${!name:-}" ]] || ENVIRONMENT+=("$name=${!name}")
done
# As scripts/build-rust.sh: Xcode 27's linker writes macro libraries that dyld refuses once cargo strips them.
ENVIRONMENT+=(CARGO_PROFILE_RELEASE_STRIP=none)

# From rust/, where the toolchain is pinned.
cd "$ROOT/rust"
if [[ ! -d "$(env -i "${ENVIRONMENT[@]}" rustc --print target-libdir --target "$TARGET")" ]]; then
  echo "error: run 'rustup target add $TARGET' in rust/, then build again" >&2
  exit 1
fi
env -i "${ENVIRONMENT[@]}" cargo build --locked --release --target-dir target/pairing-proof \
  --target "$TARGET" -p trail-pairing-proof-c

ARCHIVE="target/pairing-proof/$TARGET/release/libtrail_pairing_proof_c.a"
mkdir -p "$FOLDER"
# The same archive keeps its date, so Xcode does not link again.
cmp -s "$ARCHIVE" "$FOLDER/libtrail_pairing_proof_c.a" || cp "$ARCHIVE" "$FOLDER/"
