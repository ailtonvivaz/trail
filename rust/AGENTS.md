# Rust: the daemon, the CLI and the MCP server

A Cargo workspace, one crate per module. `trail-daemon` builds `traild`, the one process that owns devices;
`trail-cli` builds `trail`, the command line and, as `trail mcp`, the MCP server. They run on macOS; on Linux they
serve Android devices and physical iPhones, on Windows Android devices.

| Crates | What |
| --- | --- |
| `trail-base`, `trail-logging`, `trail-host` | Errors, clocks, cancellation, streams; logs and their privacy rule; everything asked of the operating system |
| `trail-api`, `trail-wire`, `trail-client-models` | Contract types generated from `Contracts/openapi.yaml`; domain ↔ contract; what CLI and MCP show |
| `trail-device`, `trail-runtime`, `trail-session` | Device models and intent gates; input, screen, perception, settle detection; sessions and who may use a device |
| `trail-tools`, `trail-application`, `trail-diagnostics`, `trail-network`, `trail-location`, `trail-react-native`, `trail-workspace` | Tools over a session; apps; logs, crashes and performance; traffic; location; React Native; Scenarios |
| `trail-daemon`, `trail-daemon-*`, `trail-remote` | Transport, routes and observation topics; application, operations, runtime and files of the daemon; remote access |
| `trail-client`, `trail-cli`, `trail-args`, `trail-mcp`, `trail-tool-calls` | The daemon's client, the command line and its parser, the MCP server, calls in batches and Scenarios |
| `trail-ios-*` | iOS Simulator (CoreSimulator, CoreDevice, HID, host accessibility) and physical iPhone (`trail-ios-device*`, over [native](../native/AGENTS.md)) |
| `trail-android*` | adb, Emulator and physical Android; the host side of the Runner ([android/AGENTS.md](../android/AGENTS.md)) |
| `trail-media-*`, `trail-screen-recording`, `trail-videotoolbox`, `trail-h264`, `trail-sound-*`, `trail-*-sound` | Captures, video and sound |
| `trail-pairing-proof`, `trail-pairing-proof-c` | The proof of a nearby pairing code (OPAQUE), and its device half as the C library Trail Mobile links; nothing of one system in them |
| `trail-conformance`, `trail-bench` | Compares two daemons; measurements |
| `trail-version-info` | Build script helper: the product name and version in the file details of the Windows programs |

`rust/swift/TrailFoldDrawing` is the one Swift piece `traild` loads, on a Mac: RealityKit draws foldables in 3D.

## Rules

- **Decide once, in the daemon.** Waiting, settle detection, re-grounding, fingerprints and state detection live in
  `trail-runtime` and `trail-session`. The CLI, the MCP server and the apps never keep a copy of a heuristic.
- **`DeviceSession` is the single device runtime.** Consumers get session-scoped capabilities through
  `DeviceSessionAccess` (`trail-session/src/session/session_handle.rs`); a finite operation releases its claim on
  success, on error and when its future is dropped. No facade over every capability, no dormant fallback transport.
- **Settle detection is part of the action**: the response carries the synchronization result. No separate endpoint.
- **Providers report facts.** A platform that cannot do something fails with a clear `TrailError` code and a
  remediation, never with a silent no-op. Both platforms answer the same question through the same capability.
- **Coordinates are normalized** to `0.0...1.0`; the provider converts to points or pixels.
- **System permissions only after a user gesture**: `LocalNetworkIntent` and `SystemAudioRecordingIntent`
  (`trail-device`). Only an explicit gesture calls `grant()`; startup only `restore`s a past grant.
- **Trail never unlocks a device.** What needs it unlocked fails with `device_not_ready` / `device_locked`.
- **No text heuristics.** State is read from structure and platform signals, never from words on the screen. The
  daemon stores no localized text.
- **No swallowed `Err`.** An expected, non-fatal error is handled explicitly and logged at debug level with context.
  Logged values say whether they are public or private; strings, paths, URLs and outside errors are private.
- **`unsafe` only where a system is called**: modules named `native`, `trail-windows` and `native/`. The workspace
  denies it elsewhere. Cancellation is dropping a future: what must finish runs in an owned task.
- **Not only a Mac.** Ask the system through `trail-host`; code for one system sits behind `cfg` and the others fail
  with a clear error. Where both exist, `native/` is the Mac's and `portable/` the one of Linux and Windows, with the same
  interface.
- iOS uses host paths only: no XCUITest runner, no automation of the Simulator app's windows.
- Use the user's adb server (`127.0.0.1:5037`); never start a private one, never kill it.
- A physical iPhone installs through CoreDevice when Xcode is on the Mac, else through the device services; never try
  the other route after a failure.
- A destructive effect on a physical device goes through `confirmation_required`, naming the app when it is about one:
  a yes about one app is not a yes about another. One exception: a reading someone asked for restarts a frozen
  `axauditd` by itself, once, and only with VoiceOver known to be off (`frozen_accessibility.rs`).

## CLI and MCP

- Names of tools, commands and flags are a contract with agents and scripts: load the `add-feature` skill before
  adding or changing one.
- Tools: `trail-mcp/src/tools/*.rs`, toolsets in `toolsets.rs`, questions to the person in `human_input.rs`, the CLI↔MCP
  map in `skill/cli_commands.rs`. The agent guides are the Markdown files in `/skills`, embedded at build time.
- Commands: `trail-cli/src/*_command.rs`; `--device` and `--json` everywhere, `--confirm` where the effect needs a yes.
- Changed the catalog, the help or the map? Check the diff of the recorded texts (`tests/golden`) by hand, record them
  again and refresh `Contracts/skill-commands.md` (`trail guide commands`), which Trail Desktop installs.
- Trail does not limit agents. Over MCP it asks only when the effect leaves the test device or cannot be undone, whoever
  is calling; an unanswered question runs nothing and the agent goes on (`confirmation_unanswered`).
- Everything an agent or a script reads is English, never localized.

## Build and test

```sh
scripts/build-rust.sh                                  # debug; `release` for what ships
(cd rust && cargo test -p <crate> [--test suite] [<file>::<name>])
(cd rust && cargo clippy -p <crate> --all-targets)
```

- `tests/*.rs` of a crate are one program, `tests/suite.rs`: linking the crate once per file was most of a test build. A
  new file goes in its list (`scripts/test_rust_suites.py` fails otherwise) and shares helpers with `use crate::support`.
- Run the tests you wrote or changed, not the workspace. Fakes: `trail_base::testing` (`FakeRuntimeClock`,
  `FakeIdGenerator`) and `trail_session::testing` (`FakeSessionAdapter`, `FakeStageBarrier`, `RuntimeConformanceHarness`),
  behind each crate's `testing` feature. Wait on signals and injected clocks, never on sleeps.
- CI tests, on a pull request, the crates that changed since they last passed and the ones that use them
  (`scripts/ci_rust_tests.py`); all of them on `main`. A test that reads another
  crate's files breaks that choice: move the files to `Tests/Fixtures`.
- A new `testing` feature: `python3 scripts/generate-rust-test-features.py`. A new or upgraded crate:
  `python3 scripts/generate-rust-licenses.py`; permissive licenses only, and commit `Cargo.lock`.
- Driving a device to check a change goes through your own build of Trail: `verify-on-device` skill.
