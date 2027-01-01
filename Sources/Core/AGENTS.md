# Core

What the apps' Swift packages share. Product logic (sessions, waiting, settle detection, tools) is not here: it is in
the daemon ([rust/AGENTS.md](../../rust/AGENTS.md)), and the apps reach it through `TrailClient`.

| Module | What |
| --- | --- |
| `TrailAPITypes`, `TrailCoreAPI` | Types generated from `Contracts/openapi.yaml`; session-scoped contracts |
| `TrailInstallation` | Paths, product version, build identity, daemon coexistence, update feed |
| `TrailLogging` | `TrailLogger` and the log privacy rule |
| `TrailRemotePairing` | The digests pairing names a key and an authority by |
| `TrailToolCalls` | Tool calls written as steps, read back for the Scenario screens |
| `TrailGestureGeometry`, `TrailVideoTiming` | Multi-finger layout of the mirror; video clocks and still stretches |

## Rules

- **Never decide twice.** A value the daemon answers is not worked out again here. Where both sides must compute the
  same thing, change both and keep the shared proof: `TrailInstallation` ↔ `trail-host` and `trail-client`
  (which daemon runs, build identity), `TrailRemotePairing` ↔ `trail-remote`, `TrailGestureGeometry` and
  `TrailVideoTiming` ↔ `trail-runtime`. The proof of a nearby pairing code has no Swift copy: both sides run
  `rust/crates/trail-pairing-proof`.
- **Contracts stay engine-free.** `TrailCoreAPI` and `TrailAPITypes` never expose a type or a concept of an external
  engine or tool (a simulator framework, adb, a test runner).
- **Coordinates are normalized** to `0.0...1.0`. Conversion to points happens where something is drawn.
- **No silent `catch`.** An expected, non-fatal error is caught explicitly and logged at debug level with context.
- **Logs are private by default.** `privacy: .public` compiles only for `TrailLogSafe` types (numbers, closed enums,
  ids Trail generates). Strings, paths, URLs and error descriptions from outside stay private.

## Tests

`TrailInstallationTests`, `TrailLoggingTests` and `TrailToolCallsTests` under `Tests/Core`: `write-tests` skill.

```sh
timeout 900 swift test --filter TrailInstallationTests
```
