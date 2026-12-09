# Hosted Desktop

Tests in `Apps/TrailDesktop/Tests`: they run with `xcodebuild test`, hosted in the app (they open a second
Trail and a window). They hold the large controller suites (`CoreRuntimeControllerTests`, `CameraControllerTests`) and
`*ControllerTests` × `Desktop*ServiceTests` pairs per area.

## Machine rule (hard)

- Run them one at a time (a single hosted-test run at a time), and not while you are using the app for something
  else: they open a second Trail window. `build-for-testing` counts as a Desktop build: one build at a time.
- Measuring: the `.xcresult` (`xcrun xcresulttool`) gives the duration per test. Measure the part that moved
  down to SwiftPM with `swift test --xunit-output`.

## What stays hosted

Only what needs the app: real rendering (mounted SwiftUI/AppKit), real AX tree, window/focus/display,
entitlements, app lifecycle, `defaults` per bundle id, integration with the app's daemon.

## What moves down

- **Formatting, state and decisions** of controllers/presentation → pure types. If the type is in the app
  target, move the logic to a module testable by SwiftPM (core/`TrailRuntime` when it is product logic —
  **single behavior across CLI and UI** —, or a presentation module without SwiftUI) and test it there.
- **Controller over a fake service** → service test (`services.md`); if it still needs the app target, it
  stays hosted but with no window and no sleep.
- **Duplicated Controller × Service pair**: a case tested at both levels stays only at the faster one, with
  the proof of breakage.

## Rules

- No sleep as a wait (SKILL.md "Time and waiting"): UI state arrives through observations; the test
  waits for the published value (`Observations`/stream), not for time.
- i18n: catalog/key-parity tests are left untouched.
- When several displays are connected, never open a window on the display the developer is working on; the
  hosted app already follows `-TrailOpenOnExternalDisplay`.

## Speed

No per-test budget in the gate; the goal is for the target to shrink to what only it proves. When a case
moves down, say which test now covers it and the `xcodebuild test` time before and after.
