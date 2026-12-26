# Real device (live)

Provider tests against an iOS simulator, Android emulator or physical device: the real Android Runner, real
`simctl`/`adb`/CoreDevice, `Real*Tests`, latency smokes; in Rust, tests marked `#[ignore]`. Gated by env
(`TRAIL_LIVE_*`, `TRAIL_REAL_*`, `ANDROID_EMULATOR_SERIAL`, `*_UDID`); without the env, `.enabled(if:)`
turns them off.

Never in the default gate nor in a suite timing measurement.

## Rules

1. **One path per critical flow.** What stays here is only what only the device proves: Android Runner handshake,
   real protocol with UiAutomation or CoreDevice, a `simctl`/`adb` command accepted by the real version, real
   stream, real permission. Output parsing, decisions and state move down to a pure function/service
   (capture the real output once and turn it into a pure-test fixture).
2. **Explicit gate.** `.enabled(if: LiveEnvironment.androidSerial != nil)` with the env named in the
   `@Suite`; tag `.live`. Without the env, the test shows up as skipped, never as failed.
3. **A device is a scarce resource.** Running needs a free simulator/emulator (at most 4 running in total),
   serial chosen by AVD name, never another contributor's device. Refactoring a live test does not require
   running it: compile it, and run it only when you have a free device.
4. **Devices only through Trail.** Setup/cleanup use Trail itself (CLI/MCP, isolated daemon), never
   AppleScript on the Simulator GUI, never kill a running Trail.
5. **Wait by signal**, never sleep: observation, snapshot until a condition with a ceiling, Runner event.
6. **Physical device:** local data is fine; nothing leaves the machine; committed logs are masked.

## Cases

One happy path per critical flow, one real error that only the device produces (Runner missing, app not
installed), and recovery (reconnecting after the device restarts) when the product promises it.

## Speed

No per-test budget; separate report. The more cases move down, the fewer device minutes.
