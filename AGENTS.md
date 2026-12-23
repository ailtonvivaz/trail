# AGENTS.md

Guide for coding agents (and people) working on Trail. `CLAUDE.md` points here.

Trail runs, inspects and automates iOS and Android devices from a Mac. One daemon (`traild`) owns the devices; the
command line and MCP server (`trail`), the Mac app (Trail Desktop) and the iPhone/iPad app (Trail Mobile) are clients
of it.

## Layout

| Path | What |
| --- | --- |
| `Sources/Core` | Shared product logic: `TrailRuntime` (device sessions, waiting, settle detection), `TrailCoreAPI` (session-scoped contracts), `TrailAPITypes`, `TrailTools`, `TrailWorkspace`, `TrailInstallation`, `TrailLogging` |
| `Sources/Server` | `TrailDaemon` (`traild`) |
| `Sources/Client` | `TrailClient`, `TrailCommandLine` (CLI), `TrailMCP`, `TrailMirror`, `TrailAppUI` (UI shared by both apps) |
| `Sources/Platforms` | iOS Simulator, iOS device and Android providers |
| `Sources/Media` | Screen stream and capture |
| `Apps/TrailDesktop`, `Apps/TrailMobile` | The two apps (XcodeGen `project.yml`) |
| `Executables` | Package that builds `trail` and `traild` |
| `Contracts` | `openapi.yaml`, `websocket.yaml` and golden fixtures: the source of the protocol |
| `Tests` | Mirrors `Sources` (`Tests/<Area>/<Module>Tests`); `Tests/Support` and `Tests/Fixtures` hold shared helpers and samples |
| `android` | Android Runner (Kotlin, instrumentation with `UiAutomation`) |
| `ios` | `TrailHooks`, the dylib injected into simulator apps for network and camera, and `TrailMicrophone`, the virtual audio driver simulators read for simulated microphone input |
| `native` | Rust crate for physical iPhones (`TrailIDevice`) and the vendored `idevice` |
| `scripts` | Build, CI, localization (`xcstrings.py`), benchmarks and verification tools |

## Build and test

Requirements: macOS 26.3, Xcode 27 (Swift 6.4), XcodeGen. Building needs the macOS 27 SDK (the apps run on macOS 26.3+). Android work also needs the Android SDK.

```sh
swift build                                   # all library targets
swift build --package-path Executables        # trail + traild
Apps/TrailDesktop/Scripts/generate-project.sh # then open or xcodebuild Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailMobile/Scripts/generate-project.sh
timeout 900 swift test --filter '^TrailRuntimeTests\.<Suite>'  # filter to the new/modified test suite
```

- **Never run the whole test suite.** Keep tests fast during development: run at most the new or modified tests while
  working; broader touched-target tests run only right before opening a PR or landing.
- Use your own `TRAIL_HOME` when running a daemon you built, so it never touches an installed Trail.

## Rules

- **Same behavior in every client.** Product logic (waiting, re-grounding, fingerprints, state detection) lives in
  `TrailRuntime`/`TrailCoreAPI` and is consumed the same way by the CLI, the MCP server and the apps. Never duplicate a
  heuristic on one side.
- **Anything the UI reads or changes, the CLI and MCP can too**, in the same change.
- **UI state updates itself.** Anything that can change outside the app reaches the UI as a topic on
  `/v0/observations`: a snapshot on subscribe, then every change. No polling.
- **Use the existing UI components** and no new visual styles. **App text is localized**: every visible string
  comes from the String Catalog and ships in every language the app supports, in the same change
  (`localize-ui-text` skill). **CLI and MCP text is English only**, never localized. Details in `Apps/AGENTS.md`
  and `Sources/Client/AGENTS.md`.
- **No silent `catch`.** An expected, non-fatal error is caught explicitly and logged at debug level with context.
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
| [`Sources/Core`](Sources/Core/AGENTS.md) | `DeviceSession`, intent gates, coordinates, contract modules, logging |
| [`Sources/Client`](Sources/Client/AGENTS.md) | CLI and MCP parity, names, brief responses, catalog and budget tests |
| [`Sources/Platforms`](Sources/Platforms/AGENTS.md) | iOS and Android providers, device ownership, live tests |
| [`Contracts`](Contracts/AGENTS.md) | OpenAPI and WebSocket contracts, generated code, routes and topics |
| [`Apps`](Apps/AGENTS.md) | Trail Desktop and Trail Mobile: XcodeGen, signing, UI components, hosted tests |
| [`android`](android/AGENTS.md) | The Kotlin Runner: build, signing, protocol |
| [`native`](native/AGENTS.md) | The Rust library for physical iPhones: C ABI, vendored code, licenses |

A new `AGENTS.md` gets a sibling `ln -s AGENTS.md CLAUDE.md`; `scripts/check-agents-md.sh` (CI) fails otherwise.

## Skills

Project skills live in `.claude/skills` (also reachable as `.agents/skills`):

- Fixing a bug: `fix-bug`.
- Writing or changing tests: `write-tests`.
- Any user-visible text or translation: `localize-ui-text`.
- Adding a feature, an MCP tool, a CLI command or flag: `add-feature`.
- Proving a change on a simulator or emulator with Trail itself: `verify-on-device`.
