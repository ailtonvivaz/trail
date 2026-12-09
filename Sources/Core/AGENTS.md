# Core

Shared product logic, used the same way by the daemon, the CLI, the MCP server and the apps:

| Module | What |
| --- | --- |
| `TrailRuntime` | `DeviceSession` runtime, waiting, settle detection, perception, input, intent gates, device models |
| `TrailCoreAPI`, `TrailAPITypes` | Session-scoped contracts; types generated from `Contracts/openapi.yaml` |
| `TrailTools` | Tool capabilities (location, camera, network, logs, accessibility, …) over the session |
| `TrailWorkspace` | Scenario files and the workspace on disk |
| `TrailInstallation` | Paths, product version, daemon coexistence, update feed |
| `TrailLogging` | `TrailLogger` and the log privacy rule |
| `TrailGestureGeometry`, `TrailRemotePairing` | Gesture layout shared by CLI/MCP and the mirror; Remote pairing |

## Rules

- **Decide once, here.** Waiting, settle detection, re-grounding, fingerprints and state detection live in
  `TrailRuntime`/`TrailCoreAPI`. A client that needs a decision calls this code; it never keeps its own copy.
- **`DeviceSession` is the single device runtime.** Consumers get session-scoped capabilities through
  `DeviceSessionAccess` (`TrailRuntime/Session/SessionHandle.swift`). A `SessionHandle` is closed explicitly; a finite
  operation releases its claim in `finally` (success and error alike), as `withClaim` does. No monolithic facade
  over every capability, no dormant fallback transport.
- **Settle detection is part of the action.** An input action's response carries its synchronization result (the
  terminal snapshot when it waited). No separate endpoint or wait call for "did it settle".
- **Platform-neutral.** `TrailRuntime` imports only Foundation, `Synchronization`, `Crypto`, `DequeModule`,
  `TrailLogging` and `TrailGestureGeometry`; the `runtimeImportBoundary` test in `TrailRuntimeTests` fails on
  anything else. Platform work goes behind a capability protocol implemented in `Sources/Platforms`.
- **Contracts stay engine-free.** `TrailCoreAPI` and `TrailAPITypes` never expose a type or a concept of an external
  engine or tool (a simulator framework, adb, a test runner).
- **Coordinates are normalized** to `0.0...1.0`. Conversion to points or pixels happens at the platform edge.
- **System permissions only after a user gesture.** A protected API waits on an intent gate: `LocalNetworkIntent`
  and `SystemAudioRecordingIntent` in `TrailRuntime/Device/`. Only an explicit gesture calls `grant()`; startup only
  `restore`s a past grant. A new protected API gets the same kind of gate.
- **No text heuristics.** State is read from structure (roles, nodes, platform signals), never from words on the
  screen: a word list covers one language and one app. The daemon stores no localized text; clients word it.
- **No silent `catch`.** An expected, non-fatal error is caught explicitly and logged at debug level with context.
- **Logs are private by default.** `privacy: .public` compiles only for `TrailLogSafe` types (numbers, closed enums,
  ids Trail generates). Strings, paths, URLs and error descriptions from outside stay private.

## Tests

`TrailRuntimeTests`, `TrailToolsTests`, `TrailWorkspaceTests`, `TrailInstallationTests`, `TrailLoggingTests` under
`Tests/Core`. Fakes and harnesses for the runtime (`FakeSessionAdapter`, `FakeRuntimeClock`,
`RuntimeConformanceHarness`) are in `Tests/Support/TrailRuntimeTestSupport`. Wait on signals and injected clocks,
never on sleeps: `write-tests` skill.

```sh
timeout 900 swift test --filter TrailRuntimeTests
```
