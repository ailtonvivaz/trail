#!/usr/bin/env bash
# Builds native/TrailIDevice (Rust staticlib over the vendored idevice) and places it at
# native/TrailIDevice/out/libtrail_idevice.a, where Package.swift links it.
# Cached by the hash of the vendored sources + the crate, under .build/trail-idevice/<hash>/.
#
# Usage: scripts/build-trail-idevice.sh [--universal]
#   --universal  arm64 + x86_64 in one fat archive, for the Release app (which ships both slices).
#                Without it, only the host architecture (what a Debug build links).
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/.." && pwd)
crate_dir="$root_dir/native/TrailIDevice"
vendor_dir="$root_dir/native/vendor/idevice"
out_dir="$crate_dir/out"

universal=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal) universal=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if ! command -v cargo >/dev/null 2>&1; then
  echo "cargo is required (rustup.rs). The physical iPhone transport is a Rust staticlib." >&2
  exit 1
fi

# The C objects the crates compile (through `cc`) take the host's macOS as their minimum unless told
# otherwise: built on macOS 27.2, 300 of them said minos 27.2 inside a Trail that promises 26.3, and
# ld only warned. Pin the minimum Package.swift declares, and make it part of the cache key.
deployment_target="$(sed -n 's/.*\.macOS("\([0-9.]*\)").*/\1/p' "$root_dir/Package.swift" | head -1)"
[[ -n "$deployment_target" ]] || { echo "no .macOS(...) platform in Package.swift" >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET="$deployment_target"

hash=$(cd "$root_dir" && { find native/vendor/idevice native/TrailIDevice -type f \
  -not -path '*/out/*' -not -path '*/target/*' -print0 | sort -z | xargs -0 shasum -a 256; \
  rustc --version; echo "macos $MACOSX_DEPLOYMENT_TARGET"; } | shasum -a 256 | cut -c1-16)
lib="libtrail_idevice.a"
target_root="$root_dir/.build/trail-idevice/target"

# Builds one cargo target ("" = host) into $1/$lib.
build_into() {
  local cache_dir="$1" triple="$2"
  [[ -f "$cache_dir/$lib" ]] && return 0
  echo "Building trail-idevice ($hash${triple:+, $triple})…" >&2
  mkdir -p "$cache_dir"
  local target_args=()
  [[ -n "$triple" ]] && target_args=(--target "$triple")
  build() { CARGO_TARGET_DIR="$target_root" cargo build --release --locked \
    --manifest-path "$crate_dir/Cargo.toml" ${target_args[@]+"${target_args[@]}"} "$@"; }
  if ! build 2>"$cache_dir/build.log"; then
    # H-4: Xcode 27.2 RC's ld wrote proc-macro dylibs dyld refused ("mis-aligned LINKEDIT string pool").
    # Fall back to an older Xcode only when that is the failure.
    if grep -q "LINKEDIT\|E0463" "$cache_dir/build.log" && [[ -d /Applications/Xcode-26.2.0.app ]]; then
      echo "Retrying with Xcode 26.2's linker (H-4)…" >&2
      # The refused proc-macro dylibs stay in the target dir and cargo reuses them (a new DEVELOPER_DIR is
      # not part of its fingerprint), so the retry failed the same way until they are gone.
      rm -rf "$target_root"
      DEVELOPER_DIR=/Applications/Xcode-26.2.0.app/Contents/Developer build 2>"$cache_dir/build.log" \
        || { cat "$cache_dir/build.log" >&2; exit 1; }
    else
      cat "$cache_dir/build.log" >&2
      exit 1
    fi
  fi
  if [[ -n "$triple" ]]; then
    cp "$target_root/$triple/release/$lib" "$cache_dir/$lib"
  else
    cp "$target_root/release/$lib" "$cache_dir/$lib"
  fi
}

if [[ "$universal" -eq 1 ]]; then
  # The Release app is universal: a host-only archive links on arm64 and leaves the x86_64 slice
  # without the physical iPhone adapter, or fails the link. Both triples, then one fat archive.
  cache_dir="$root_dir/.build/trail-idevice/$hash-universal"
  if [[ ! -f "$cache_dir/$lib" ]]; then
    triples=(aarch64-apple-darwin x86_64-apple-darwin)
    if command -v rustup >/dev/null 2>&1; then
      installed=$(rustup target list --installed)
      for triple in "${triples[@]}"; do
        grep -qx "$triple" <<<"$installed" || rustup target add "$triple" >&2
      done
    fi
    slices=()
    for triple in "${triples[@]}"; do
      build_into "$root_dir/.build/trail-idevice/$hash-$triple" "$triple"
      slices+=("$root_dir/.build/trail-idevice/$hash-$triple/$lib")
    done
    mkdir -p "$cache_dir"
    lipo -create "${slices[@]}" -output "$cache_dir/$lib"
  fi
else
  cache_dir="$root_dir/.build/trail-idevice/$hash"
  build_into "$cache_dir" ""
fi

# No object may ask for a newer macOS than Trail promises: ld links it with a warning and the daemon
# can fail only on the older Mac.
check_minimum() {
  local archive="$1" scratch newest
  scratch="$(mktemp -d)"
  for arch in $(lipo -archs "$archive"); do
    mkdir -p "$scratch/$arch"
    if [[ "$(lipo -archs "$archive")" == "$arch" ]]; then cp "$archive" "$scratch/$arch/a.a"
    else lipo -thin "$arch" "$archive" -output "$scratch/$arch/a.a"; fi
    (cd "$scratch/$arch" && ar x a.a && rm a.a)
  done
  newest="$(find "$scratch" -name '*.o' -exec vtool -show-build {} \; 2>/dev/null \
    | awk '/minos/ { print $2 }' | sort -t. -k1,1n -k2,2n | tail -1)"
  rm -rf "$scratch"
  if [[ -n "$newest" && "$(printf '%s\n%s\n' "$newest" "$MACOSX_DEPLOYMENT_TARGET" | sort -t. -k1,1n -k2,2n | tail -1)" != "$MACOSX_DEPLOYMENT_TARGET" ]]; then
    echo "$archive has objects for macOS $newest; Trail promises $MACOSX_DEPLOYMENT_TARGET" >&2
    exit 1
  fi
}
check_minimum "$cache_dir/$lib"

mkdir -p "$out_dir"
cp "$cache_dir/$lib" "$out_dir/$lib"
cp "$crate_dir/include/trail_idevice.h" "$out_dir/trail_idevice.h"
echo "$out_dir/$lib"
