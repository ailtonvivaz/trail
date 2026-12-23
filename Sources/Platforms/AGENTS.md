# Platforms

Providers that make a real device answer the capabilities `TrailRuntime` defines. The runtime and the clients never
know which platform answered.

| Module | Talks to the device through |
| --- | --- |
| `iOS/TrailIOSSimulator` | `simctl` for lifecycle and lists, CoreSimulator/CoreDevice and the simulator HID (`Input/`: DTUHID, Indigo) for input, host accessibility for perception |
| `iOS/TrailIOSSimulatorTools` | Simulator tools (permissions, biometrics, location, screen reader, network hooks) |
| `iOS/TrailIOSDevice`, `iOS/TrailIOSDeviceTools` | Physical iPhone: usbmuxd, lockdown, Bonjour discovery, CoreDevice services |
| `iOS/TrailIOSDeviceIDevice` | The Rust `trail_idevice` library over its C ABI (see [native/AGENTS.md](../../native/AGENTS.md)); built only when `native/TrailIDevice/out/libtrail_idevice.a` exists |
| `iOS/TrailIOSAccessibility`, `iOS/TrailIOSShared`, `iOS/TrailIOSDeviceFrame` | Shared iOS accessibility, models, device frames |
| `Android/TrailAndroidADB` | The adb server's wire protocol, on the user's default server (`127.0.0.1:5037`) |
| `Android/TrailAndroidEmulator`, `Android/TrailAndroidDevice` (+ `*Tools`) | Emulator and physical Android providers |
| `Android/TrailAndroidEmulatorControl` | The emulator's gRPC (screen, input, fold, camera, GPS) |
| `Android/TrailAndroidShared` | The Android Runner: install, launch, private protocol (see [android/AGENTS.md](../../android/AGENTS.md)) |

## Boundaries

- A provider implements the capability protocols of `TrailRuntime` (`DeviceSessionConnection` and the rest). Product
  decisions (waiting, settle, state detection) stay in `TrailRuntime`; a provider reports facts.
- Both platforms answer the same question through the same capability. A platform that cannot do something fails
  with a clear `TrailError` code and a remediation, never with a silent no-op.
- Coordinates arrive normalized (`0.0...1.0`); the provider converts to the device's points or pixels.
- iOS work uses host paths (simulator HID, accessibility, CoreDevice, idevice services). There is no XCUITest runner
  on iOS; don't add one as a fallback.
- A physical iPhone installs an app through CoreDevice (`devicectl`, injected into `TrailIOSDevice` by the daemon as
  `IOSDeviceHostInstalling`) when Xcode is on the Mac, and through the device services otherwise. Never try the other
  route after a failure: the first may have reached the device.
- Never automate the Simulator app's GUI (AppleScript, UI scripting, menus): every simulator operation is headless.
- `TrailAndroidADB` uses the user's adb server and never starts a private one (it would take USB devices away from
  other tools). Never kill or restart the user's adb server.
- `TrailAndroidEmulatorControl/Generated` is generated from `Proto/emulator_controller_subset.proto` with
  `scripts/generate-android-emulator-grpc.sh`; edit the proto and regenerate, never the generated Swift.

## Devices belong to their user

- **Trail never unlocks a device.** A locked device keeps streaming and accepting touch so its user can unlock it;
  what needs it unlocked fails with `device_not_ready` / `device_locked` until then.
- **Never trigger a system permission prompt on your own** (listing devices, connecting, starting the daemon). Code
  that needs Local Network, the camera or audio waits on the intent gate in `TrailRuntime/Device/`.
- A destructive effect on a physical device (erase, uninstall, reset permissions, forget) goes through
  `confirmationRequired` on `DeviceSessionAccess`, and the CLI/MCP surface asks for `--confirm`. When the effect is on
  one app, the request names it as the `subject`: a yes about one app is not a yes about another.
- Read state from structure and platform signals, never from localized text on the screen.

## Tests

- Unit tests run on fakes (`Tests/Platforms/<platform>/<Module>Tests`, `Tests/Support/TrailRuntimeTestSupport`).
  Capture a real command's output once and turn it into a fixture for a pure parsing test.
- Live tests are gated by environment and skipped without it: `TRAIL_RUN_IOS_INTEGRATION` +
  `TRAIL_IOS_INTEGRATION_DEVICE`, `TRAIL_RUN_ANDROID_INTEGRATION` + `TRAIL_ANDROID_INTEGRATION_DEVICE`. Use a
  simulator or emulator of your own. `write-tests` skill, `references/live-devices.md`.
- Driving a device by hand to check a change goes through your own build of Trail, never `simctl`, `adb` or `xcrun`
  directly: `verify-on-device` skill.
