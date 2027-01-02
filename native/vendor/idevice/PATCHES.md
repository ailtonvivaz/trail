# idevice as vendored by Trail

- **Upstream:** <https://github.com/jkcoxson/idevice>, tag `v0.1.68` (`d32c818`), the `idevice/` crate only.
  MIT license (`LICENSE-idevice.txt`, Jackson Coxson).
- **device-hub-ios patch** (MIT, `LICENSE-device-hub-ios.txt`, JaviSoto): `idevice-device-hub.patch` (made against
  `a64b886`), applied with `git apply --3way` on top of `v0.1.68`. It brings the HEVC stream of `displayservice`
  (RTP/RTCP depacketization), the HID API (universalhid + Indigo), personalized DDI and Remote Pairing.
- **Conflict resolution:**
  - `services/core_device/hid.rs`: the patch's version in full. Upstream multitouch (#119) and `mainKeyboard` (#132)
    are left out. The patch had replaced upstream's `IndigoHidClient::send_digitizer` with a "not wire-compatible"
    error; Trail restores it (`send_digitizer(point, event_type, edge, target)` + `build_indigo_digitizer_request`,
    point normalized to 0…1, `HidInputError::InvalidDigitizerPoint`) because it performs the edge swipe on iOS 27.3.
  - `tss.rs`: both sides merged (upstream's Cryptex1 functions + the patch's tests).
  - `remote_pairing/mod.rs`: the patch's version (consistent with its `responder.rs`/`tls_psk.rs`). Not used by Trail.
  - `pairing_file.rs`: upstream (the patch only added a test).
- **Trail's own patches:**
  - `services/os_trace_relay.rs`: an unknown log level becomes `LogLevel::Other` instead of ending the stream, and
    `start_trace` asks for every kind of entry but signposts (`MessageFilter` `0xFFF7`, upstream `0xFFFF`): none
    ever came out as a log line, and with them on an app took about six times longer to answer an accessibility
    request (iOS 27.3). `start_trace_with` also chooses whether debug lines come (`StreamFlags` `0x20`): with them
    every process of the device sends its own, whichever one the stream is for, and the device's log service took
    four to five times more CPU, a whole core while a keyboard opened (iOS 27.3).
  - `services/core_device/mod.rs`: `CoreDeviceServiceClient::invoke_streaming_with_plist` goes from `pub(crate)` to
    `pub`, for the generic `coredevice_stream_open` channel of `trail-idevice` (the process termination monitor).
  - `sni.rs` (security): upstream's TLS verifier (`NoServerNameVerification`) accepted any certificate and any
    handshake signature. With the iPhone reached directly by IP (Bonjour), anyone repeating the announcement on the
    network could pose as the device and receive taps and typed text. It is replaced by `PinnedDeviceCertificate`,
    which accepts only the pair record's `DeviceCertificate` and verifies the TLS 1.2/1.3 signature with the
    provider's algorithms. It applies to all lockdown TLS, over Wi-Fi and USB; a swapped certificate fails with
    `InvalidCertificate`.
  - `services/core_device/orientation_service.rs`: `OrientationServiceClient::set_orientation` (`changeOrientation`
    with `_0` = the orientation name, the request `devicectl device orientation set` sends) and
    `Orientation::as_wire`.
  - `services/core_device/errors.rs`, `mod.rs`: `CoreDeviceError::refusal` tells an error envelope with the device's
    sentences, domains and codes; the debug print put its encoded bytes in front of the person.
  - `lib.rs`: `IdeviceError::Socket` shows the `io::Error` (`device socket io failed: No route to host (os error
    65)`), so a denied Local Network permission can be told apart from a device that left the network.
    `PairingDialogResponsePending`, `UserDeniedPairing` and `PasswordProtected` no longer need the `pair` feature: a
    lockdown session is refused with them too, and Trail tells a locked device from an untrusted one by them.
  - `services/dvt/message.rs`: a payload that is not a binary plist stays in `raw_data` only. The activity trace tap
    pushes its blocks raw, and upstream ended the connection on the first one, reading it as a keyed archive. `Message::is_error` says whether a
    reply is an error.
  - `services/dvt/remote_server.rs`: the debug lines of the reader carry the size of a message and never its content
    (a tap's blocks hold HTTP headers and bodies), and `Channel::call_method_with_reply` goes from `pub(crate)` to
    `pub`, for the tap's `stop`, whose reply says the device stopped.
- **`trail.patch`:** the full diff of this tree against `v0.1.68`, to redo or audit the vendoring. It does not yet
  include the `send_digitizer` restore, the `MessageFilter` of `os_trace_relay.rs` and the `mod.rs`, `sni.rs`,
  `orientation_service.rs`, `errors.rs`, `lib.rs` and `dvt` patches above; regenerate it before the next update.
- **Left out of the product:** downloading the DDI from a third-party mirror, and `tools/`.

To update: clone the new tag, `git apply --3way trail.patch`, resolve, run `cargo test --lib`, and check the stream,
HID and `remoteAXService` on an iPhone before landing.

## Features that stay off (security)

- `pair` and `remote_pairing`: they make keys and certificates with `rsa` 0.9, whose private key operations leak
  timing (RUSTSEC-2023-0071, fixed in 0.10). Trail only reads the pair record the Mac already has; before enabling
  either, move `src/ca.rs` and `src/remote_pairing` to `rsa` 0.10.
- `restore` / `preboard_service` / `restore_recovery`: `services/restore/data_request.rs` forwards a URL and headers
  that come from the device (`RequestURL`) to the network with no host allowlist (SSRF if enabled). Trail does not
  restore devices; do not enable these features in `trail-idevice` without first restricting to `https` on Apple
  hosts and refusing loopback, private networks and headers containing CR/LF.
- `_http` (pulled in by `tss`, `tunneld`, `restore`): the crate's own HTTP client (`src/http.rs`) does not reject
  CR/LF in headers or paths, adds `size + 2` without an overflow check in chunked decoding, and keeps headers when
  following a cross-origin redirect. It is outside Trail's build; before enabling any feature that needs it, fix
  those three points in the vendored code and record it here.
