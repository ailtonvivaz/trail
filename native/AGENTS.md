# Native (physical iPhone transport)

`TrailIDevice` (crate `trail-idevice`) puts what Trail needs from a physical iPhone over the vendored `idevice` crate:
usbmuxd, lockdown, the CoreDevice tunnel, the display stream, HID, logs and device services.
`rust/crates/trail-ios-device-idevice` is its one user and links it into `traild`; `scripts/build-rust.sh` builds it with
the rest ([rust/AGENTS.md](../rust/AGENTS.md)).

| Path | What |
| --- | --- |
| `TrailIDevice/src` | The crate |
| `TrailIDevice/LICENSES.md` | The license of each of its crates |
| `vendor/idevice` | The vendored `idevice` crate, with Trail's patches listed in `PATCHES.md` |
| `vendor/jktcp` | The vendored `jktcp` crate, the TCP stack inside the tunnel, with its own `PATCHES.md` |

## Rules

- Product decisions stay in the daemon (`rust/crates`). This crate moves bytes and reports facts.
- Its functions keep a C shape. Each one is null-safe: a null pointer argument returns null/empty, never crashes. Strings
  and bytes it returns are freed with `trail_idevice_string_free` and `trail_idevice_bytes_free`, and no callback runs
  after the close of its handle returns.
- A changed signature or meaning bumps `TRAIL_IDEVICE_ABI_VERSION` (`src/lib.rs`) and `EXPECTED_ABI_VERSION`
  (`trail-ios-device-idevice`).
- It never unlocks a device.
- A log stream (`os_trace_relay`) is one per generation, of the whole device, and its readers follow it through
  `src/log_share.rs`. Never open one of a single process: the iPhone keeps it after it closes, and stops near 250 of them.
- Tests: `cargo test --manifest-path native/TrailIDevice/Cargo.toml`.

## Vendored idevice

- Prefer the crate's public API. A change inside `vendor/idevice` is recorded (file, what, why) in
  `vendor/idevice/PATCHES.md`. Keep the upstream license files next to it.
- Enable `idevice` features in `TrailIDevice/Cargo.toml` only for what Trail calls.

## Licenses

- No copyleft crate (GPL, AGPL, LGPL), not even optional or build-only.
- Adding or upgrading a crate: update `TrailIDevice/LICENSES.md` (from `cargo metadata`) and the root
  `THIRD_PARTY_LICENSES.txt`, then regenerate the credits with `python3 scripts/generate-credits.py`.
  `scripts/ci-credits-gate.sh` fails a release whose credits are stale.
- It also changes `rust/Cargo.lock`: run `python3 scripts/generate-rust-licenses.py`. `scripts/test_rust_licenses.py`
  (CI) fails when `rust/THIRD_PARTY_LICENSES.txt` does not match it.
- Commit both `Cargo.lock` files with the change; the builds use `--locked`.
