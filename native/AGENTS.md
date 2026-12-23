# Native (physical iPhone transport)

`TrailIDevice` is a Rust static library (`libtrail_idevice.a`) that gives Swift a C ABI over the vendored `idevice`
crate: usbmuxd, lockdown, the CoreDevice tunnel, the display stream, HID, logs and device services. Swift reaches it
through the `CTrailIDevice` target and `Sources/Platforms/iOS/TrailIOSDeviceIDevice`.

| Path | What |
| --- | --- |
| `TrailIDevice/src` | The crate (`lib.rs` exports the ABI) |
| `TrailIDevice/include/trail_idevice.h` | The C header Swift imports, written by hand |
| `TrailIDevice/swiftpm/anchor.c` | The one C source of the `CTrailIDevice` SwiftPM target |
| `TrailIDevice/out/` | Build output (ignored) |
| `TrailIDevice/LICENSES.md` | Licenses of every crate in the library |
| `vendor/idevice` | The vendored `idevice` crate, with Trail's patches listed in `PATCHES.md` |

## Build

```sh
scripts/build-trail-idevice.sh              # host architecture, for Debug
scripts/build-trail-idevice.sh --universal  # arm64 + x86_64, for the Release app
```

- Needs `cargo` (rustup). The build is cached under `.build/trail-idevice/<hash>` by the hash of the crate, the
  vendored sources, `rustc` and the deployment target, and lands in `TrailIDevice/out/libtrail_idevice.a`.
- `Package.swift` declares `CTrailIDevice`, `TrailIOSDeviceIDevice` and `CTrailIDeviceTests` only when that file
  exists, so a checkout without Rust still builds everything else (without physical iPhone support). After the first
  native build, run `swift build` again so SwiftPM picks the targets up.
- The script pins `MACOSX_DEPLOYMENT_TARGET` to the platform in `Package.swift`; don't override it.

## The C ABI

- `lib.rs`, `include/trail_idevice.h` and Swift change together. Any change to an exported signature or its
  semantics bumps `TRAIL_IDEVICE_ABI_VERSION` (`src/lib.rs`) and `TrailIDeviceLibrary.expectedABIVersion`
  (`TrailIOSDeviceIDevice/TrailIDeviceLibrary.swift`); Swift refuses a library with another ABI.
- Every exported function is null-safe: a null pointer argument returns null/empty, never crashes. Strings the
  library returns are freed with `trail_idevice_string_free`.
- `CTrailIDeviceTests` (`Tests/Platforms/iOS/CTrailIDeviceTests`) checks the ABI version, the build identity and
  null safety: `timeout 900 swift test --filter CTrailIDeviceTests`. Rust unit tests:
  `cargo test --manifest-path native/TrailIDevice/Cargo.toml`.
- Product decisions stay in Swift (`TrailRuntime`, the iOS providers). The library moves bytes and reports facts.
- The library never unlocks a device.

## Vendored idevice

- Prefer the crate's public API. A change inside `vendor/idevice` is recorded (file, what, why) in
  `vendor/idevice/PATCHES.md`. Keep the upstream license files next to it.
- Enable `idevice` features in `TrailIDevice/Cargo.toml` only for what Trail calls.

## Licenses

- No copyleft crate (GPL, AGPL, LGPL), not even optional or build-only.
- Adding or upgrading a crate: update `TrailIDevice/LICENSES.md` (from `cargo metadata`) and the root
  `THIRD_PARTY_LICENSES.txt`, then regenerate the credits with `python3 scripts/generate-credits.py`.
  `scripts/ci-credits-gate.sh` fails a release whose credits are stale.
- The crates of `rust/` have their own list: after any change to `rust/Cargo.lock`, run
  `python3 scripts/generate-rust-licenses.py`. `scripts/test_rust_licenses.py` (CI) fails when
  `rust/THIRD_PARTY_LICENSES.txt` does not match it.
- Commit `Cargo.lock` with the change; the build uses `--locked`.
