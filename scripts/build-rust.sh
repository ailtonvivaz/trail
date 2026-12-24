#!/usr/bin/env bash
# Builds the command line and the daemon (`trail`, `traild`) and, on a Mac, the library that draws
# foldables in 3D, all in rust/target/<debug|release>: build-rust.sh [debug|release]
# Trail Desktop's bundle copies them from there.
set -euo pipefail

CONFIGURATION="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v cargo >/dev/null 2>&1 || PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || { echo "cargo is required (https://rustup.rs)" >&2; exit 1; }

if [[ "$(uname -s)" == "Darwin" && -z "${MACOSX_DEPLOYMENT_TARGET:-}" ]]; then
  # The oldest macOS Trail runs on: what rustc links for and what the C code of the crates is compiled for.
  MACOSX_DEPLOYMENT_TARGET="$(sed -n 's/.*\.macOS("\([0-9.]*\)").*/\1/p' "$ROOT/Package.swift" | head -1)"
  export MACOSX_DEPLOYMENT_TARGET
fi

ARGUMENTS=(--locked -p trail-cli -p trail-daemon)
case "$CONFIGURATION" in
  debug) ;;
  release)
    ARGUMENTS+=(--release)
    # Xcode 27's linker writes proc-macro libraries that dyld refuses once cargo strips them: cargo strips
    # nothing and whoever ships the binaries strips the copies. The line tables go to a .dSYM beside each
    # binary, for crash reports.
    export CARGO_PROFILE_RELEASE_STRIP=none
    export CARGO_PROFILE_RELEASE_DEBUG=line-tables-only
    export CARGO_PROFILE_RELEASE_SPLIT_DEBUGINFO=packed
    ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac

# From rust/, where the toolchain is pinned.
(cd "$ROOT/rust" && cargo build "${ARGUMENTS[@]}")
if [[ "$(uname -s)" == "Darwin" ]]; then
  "$ROOT/scripts/build-fold-drawing.sh" "$CONFIGURATION" >/dev/null
fi
echo "$ROOT/rust/target/$CONFIGURATION"
