# Third-party notices

## Baguette

The iOS Simulator HID recipe in `rust/crates/trail-ios-input/src/indigo_transport.rs` is derived from
Baguette 0.1.77 at pinned commit `acbe952d41015a00e1c6202036f8aab17eaf210e`, licensed under the
Apache License 2.0. Trail's implementation is independently organized around its session-scoped
runtime and completion-aware dispatch, while retaining this attribution as required by the
license.

The foldable (iPhone Duo) hinge and guest key recipe — the `HIDVirtualEventService` service
shapes, the Device Hub hinge payload encoding and the `CMAngleManager` reading, implemented in
`rust/crates/trail-ios-core-device`
— and the per-panel digitizer target in `trail-ios-input` are derived from Baguette's
`Injected/HingeControl` and `docs/features/iphone-duo` at commit
`458044cceadd25a1366619b3747311ad7d959f94`, licensed under the Apache License 2.0.

## scrcpy

The mirror of a physical Android device (`rust/crates/trail-android-stream`) runs the unmodified
scrcpy server 5.0.1 by Genymobile (Copyright (C) 2018 Genymobile, Copyright (C) 2018-2026 Romain
Vimont), licensed under the Apache License 2.0. Trail does not ship the server: it downloads the
release asset `scrcpy-server-v5.0.1` from `github.com/Genymobile/scrcpy`, admits it only when its
SHA-256 is `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536`, and pushes it to the
device for the Session. Trail's client side of the video and control sockets is its own
implementation of the subset of the scrcpy wire protocol it uses.

## idevice (physical iPhone transport)

`native/vendor/idevice` is the `idevice` crate v0.1.68 (<https://github.com/jkcoxson/idevice>),
Copyright (c) Jackson Coxson, licensed under the MIT License (`native/vendor/idevice/LICENSE-idevice.txt`).
`native/TrailIDevice` links it into `traild`. Modifications are listed in
`native/vendor/idevice/PATCHES.md` and recorded in full in `native/vendor/idevice/trail.patch`.

## device-hub-ios idevice patch

The idevice patch from device-hub-ios (JaviSoto), licensed under the MIT License
(`native/vendor/idevice/LICENSE-device-hub-ios.txt`), is applied to the vendored idevice (HEVC display
stream, HID). Conflict resolutions against v0.1.68 are described in `native/vendor/idevice/PATCHES.md`.

## pinky (remoteAXService protocol)

The AXPTranslator-over-DTX client for `com.apple.accessibility.axAuditDaemon.remoteAXService`
(request/attribute numbers, archive keys, bring-up sequence) is reimplemented from pinky
(<https://github.com/DIYgod/pinky>, `internal/driver/ios/{rax,axp,observe_rax}.go`), licensed under the
Apache License 2.0. Files derived from it state so at the top and are modified for Trail's runtime: the
client in `rust/crates/trail-ios-device-accessibility`.
Apache License 2.0: <https://www.apache.org/licenses/LICENSE-2.0>.

## go-ios (DTX framing)

The DTX message framing used by the remoteAXService client follows go-ios `ios/dtx_codec`
(<https://github.com/danielpaulus/go-ios>), Copyright (c) 2019 danielpaulus, licensed under the MIT License.

## Rust crates of the physical iPhone connection

128 crates in the normal dependency graph (126 third-party, plus the vendored `idevice` and Trail's own
`trail-idevice`), all under permissive licenses (MIT, Apache-2.0, ISC, BSD-2/3-Clause, Zlib, CC0-1.0, 0BSD,
Unicode-3.0, Unlicense); none copyleft. Holders and the full license texts are in
`THIRD_PARTY_LICENSES.txt` (the same text as `Credits.rtf` in the About panel); the per-crate license
expressions, including the build-only crates, are in `native/TrailIDevice/LICENSES.md`.
`aws-lc-rs`/`aws-lc-sys` (AWS-LC) carry ISC, Apache-2.0, MIT and BSD-3-Clause terms; AWS-LC 0.47 relicensed
its former OpenSSL-derived code under Apache-2.0, so no OpenSSL/SSLeay notice is owed for it.

## H.264 encoding on Linux

The Linux build of `traild` encodes H.264 on the GPU through VA-API, or with OpenH264 on the processor.
Neither is part of the apps or of the macOS builds.

- OpenH264 (<https://github.com/cisco/openh264>), Copyright (c) 2013, Cisco Systems, licensed under the BSD
  2-Clause License. It is compiled from the source in the `openh264-sys2` crate and statically linked; it is not
  the binary Cisco distributes.
- `openh264` and `openh264-sys2` by Ralf Biedert, BSD 2-Clause License.
- `libloading` by Simonas Kazlauskas, ISC License.
- `wide` and `bytemuck` by Daniel "Lokathor" Gee, used under the MIT License.
- libva (<https://github.com/intel/libva>), Copyright (c) 2007-2011 Intel Corporation, licensed under the MIT
  License. `rust/crates/trail-h264/src/vaapi/sys.rs` declares the part of its C interface Trail uses; the library
  is the system's, loaded at run time and not shipped.

## Rust crates linked into `trail` and `traild`

Every crate of the Rust command line and daemon, on Linux and on macOS, with its license, holders and license
texts, is in `rust/THIRD_PARTY_LICENSES.txt`, which goes with those binaries (inside Trail Desktop, as
`TRAIL-RUST-LICENSES.txt` in its Resources). `scripts/generate-rust-licenses.py`
writes it from `rust/Cargo.lock`; all of them are under permissive licenses, none copyleft. The apps' credits do
not repeat it.

## lochness

`.claude/skills/localize-ui-text/scripts/lochness` is lochness 0.2.0 by Rony Fadel
(<https://github.com/ronyfadel/lochness>, commit `6c39fa580980122b6b34736dceaa44d6feac532d`), licensed under the
MIT License (`LICENSE` in that folder). It is a development tool for translating the apps and is not part of
Trail's builds.

## React logo

`Design/Icons/react-native.svg` follows the React logo (<https://github.com/facebook/react>, MIT License, Copyright (c) Meta
Platforms, Inc. and affiliates), with a heavier stroke so it reads at small sizes. It marks apps built with React Native. React
and its logo are trademarks of Meta; Trail is not affiliated with Meta.
