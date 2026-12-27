# AGENTS.md

Guide for coding agents (and people) working on Trail. `CLAUDE.md` points here.

Trail runs, inspects and automates iOS and Android devices from a Mac. One daemon (`traild`) owns the devices; the
command line and MCP server (`trail`), the Mac app (Trail Desktop) and the iPhone/iPad app (Trail Mobile) are clients
of it.

## Layout

| Path | What |
| --- | --- |
| `rust` | `traild` and `trail` (command line and MCP server), the product logic behind them (device sessions, waiting, settle detection, tools, Scenarios) and the iOS and Android providers, one crate per module |
| `Sources/Core` | What the apps' packages share: `TrailAPITypes` and `TrailCoreAPI` (contract types), `TrailInstallation`, `TrailLogging`, `TrailRemotePairing`, `TrailToolCalls`, `TrailGestureGeometry`, `TrailVideoTiming` |
| `Sources/Client` | `TrailClient` (the apps' daemon client), `TrailAgentSetup`, `TrailMirror`, `TrailAppUI` (UI shared by both apps) |
| `Sources/Media` | `TrailMedia`: drawing and playing Captures in the apps |
| `Apps/TrailDesktop`, `Apps/TrailMobile` | The two apps (XcodeGen `project.yml`) |
| `Contracts` | `openapi.yaml`, `websocket.yaml` and golden fixtures: the source of the protocol |
| `Tests` | Mirrors `Sources` (`Tests/<Area>/<Module>Tests`); `Tests/Support` and `Tests/Fixtures` hold shared helpers and samples |
| `android` | Android Runner (Kotlin, instrumentation with `UiAutomation`) |
| `ios` | `TrailHooks`, the dylib injected into simulator apps for network and camera, and `TrailMicrophone`, the virtual audio driver simulators read for simulated microphone input |
| `native` | The Rust crate that talks to physical iPhones (`TrailIDevice`) and the vendored `idevice` |
| `scripts` | Build, CI, localization (`xcstrings.py`), benchmarks and verification tools |

## Build and test

Requirements: macOS 26.3, Xcode 27 (Swift 6.4), Rust (rustup), XcodeGen. Building needs the macOS 27 SDK (the apps run on macOS 26.3+). Android work also needs the Android SDK.

```sh
scripts/build-rust.sh                         # trail + traild, in rust/target/debug
scripts/build-icons.sh                        # host tool for SwiftPM, also built by both project generators
swift build                                   # the apps' packages
Apps/TrailDesktop/Scripts/generate-project.sh # then Apps/TrailDesktop/script/build.sh, or xcodebuild on the project
Apps/TrailMobile/Scripts/generate-project.sh
(cd rust && cargo test -p <crate> --test suite <file>::)         # filter to the new/modified tests
timeout 900 swift test --filter '^TrailClientTests\.<Suite>'
```

- **Never run the whole test suite.** Keep tests fast during development: run at most the new or modified tests while
  working; broader touched-target tests run only right before opening a PR or landing.
- Use your own `TRAIL_HOME` when running a daemon you built, so it never touches an installed Trail.

## Rules

- **Same behavior in every client.** Product logic (waiting, re-grounding, fingerprints, state detection) lives in the
  daemon (`rust/crates`) and is used the same way by the CLI, the MCP server and the apps. Never duplicate a
  heuristic on one side.
- **Anything the UI reads or changes, the CLI and MCP can too**, in the same change.
- **UI state updates itself.** Anything that can change outside the app reaches the UI as a topic on
  `/v0/observations`: a snapshot on subscribe, then every change. No polling.
- **Use the existing UI components** and no new visual styles. **App text is localized**: every visible string
  comes from the String Catalog and ships in every language the app supports, in the same change
  (`localize-ui-text` skill). **CLI and MCP text is English only**, never localized. Details in `Apps/AGENTS.md`
  and `Sources/Client/AGENTS.md`.
- **No silent `catch`, no swallowed `Err`.** An expected, non-fatal error is caught explicitly and logged at debug level with context.
- **Low latency first.** Interactive communication uses the persistent WebSocket channel; REST is for bootstrap,
  diagnostics and directed operations. Settle detection after an action is part of that action's response.
- **System permissions only follow a user gesture.** Trail never triggers a macOS/iOS/Android permission prompt on its
  own (opening the app, starting the daemon, listing devices).
- **Trail never unlocks a device.** The lock belongs to the device's user.
- **Only permissive licenses inside Trail** (MIT, Apache 2.0, BSD…): nothing copied, linked or bundled may be GPL, AGPL,
  LGPL or non-commercial. An optional separate program may have any license: the user installs it from its official
  source after seeing and accepting its license, and Trail only runs it or talks to it.
- Comments explain the code as it is now. No history, no dates, no links to private documents.

## Area guides

Each area has its own `AGENTS.md` (and a `CLAUDE.md` symlink to it) with the rules, paths and tests that apply
there. Read the one for the folder you work in:

| Guide | Covers |
| --- | --- |
| [`rust`](rust/AGENTS.md) | The daemon, the CLI and the MCP server: crates, sessions, providers, unsafe code, tests |
| [`Sources/Core`](Sources/Core/AGENTS.md) | Contract modules, installation, logging |
| [`Sources/Client`](Sources/Client/AGENTS.md) | The apps' daemon client, shared UI, agent setup |
| [`Contracts`](Contracts/AGENTS.md) | OpenAPI and WebSocket contracts, generated code, routes and topics |
| [`Apps`](Apps/AGENTS.md) | Trail Desktop and Trail Mobile: XcodeGen, signing, UI components, hosted tests |
| [`android`](android/AGENTS.md) | The Kotlin Runner: build, signing, protocol |
| [`native`](native/AGENTS.md) | The physical iPhone transport: vendored code, licenses |

A new `AGENTS.md` gets a sibling `ln -s AGENTS.md CLAUDE.md`; `scripts/check-agents-md.sh` (CI) fails otherwise.

## Skills

Project skills live in `.claude/skills` (also reachable as `.agents/skills`):

- Fixing a bug: `fix-bug`.
- Writing or changing tests: `write-tests`.
- Any user-visible text or translation: `localize-ui-text`.
- Drawing or changing an icon: `create-trail-icon`.
- Adding a feature, an MCP tool, a CLI command or flag: `add-feature`.
- Proving a change on a simulator or emulator with Trail itself: `verify-on-device`.
