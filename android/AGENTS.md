# Android Runner

The Kotlin app the daemon installs on an Android device or emulator (`app.vivaz.trail.runner`). It runs as an
instrumentation (`TrailRunnerInstrumentation`, started with `am instrument -w`) and reads and drives the screen
through `UiAutomation`. It is not an `AccessibilityService`. The host side lives in
`Sources/Platforms/Android/TrailAndroidShared` ([Sources/Platforms/AGENTS.md](../Sources/Platforms/AGENTS.md)).

## Build

```sh
cd android && ./gradlew :app:packageRunnerArtifact
```

- That is the task the daemon consumes: it writes `app/build/trail-artifacts/trail-runner-android.apk` and its
  manifest (SHA-256, protocol version, build identity). The daemon never runs Gradle itself.
- The APK's `artifactGeneration` is a hash of the Gradle inputs. After any change under `android/`, repackage: the
  daemon refuses a stale APK (`AndroidRunnerSourceFreshness`) and prints this command.
- `TRAIL_RUNNER_ANDROID_ARTIFACTS=<dir>` points a daemon at another `trail-artifacts` folder.
- Toolchain: JDK 17, compile/target SDK 36, min SDK 26.

## Signing

- Local builds sign with the Android Gradle Plugin's per-machine debug key (`~/.android/debug.keystore`). One key per
  machine lets `adb install` upgrade the Runner in place across builds.
- Release builds sign with the stable Runner key from CI secrets (`TRAIL_RUNNER_KEYSTORE_BASE64` or
  `TRAIL_RUNNER_KEYSTORE_PATH`, `TRAIL_RUNNER_KEYSTORE_PASSWORD`, `TRAIL_RUNNER_KEY_ALIAS`,
  `TRAIL_RUNNER_KEY_PASSWORD`). With `CI=true`, `requireRunnerReleaseKey` fails the build when any is missing, so CI
  never ships a debug-signed APK.
- Keystores (`*.keystore`, `*.jks`) never enter the repository.

## Protocol

- The host↔Runner channel is private and versioned: `Protocol/runner-protocol.yaml` (TCP over `adb forward`,
  length-prefixed JSON, size limits). Message names and the version live on both sides: `RunnerPrivateProtocol.kt`
  and `protocolMajor`/`protocolMinor` in `app/build.gradle.kts` here, `RunnerPrivateProtocol.swift` on the host.
  Change them together; `AndroidRunnerPrivateProtocolTests` (`TrailAndroidSharedTests`) checks the YAML against the
  Swift side.
- Coordinates on the wire are normalized (`0.0...1.0`); the Runner converts to pixels.
- The Runner reports facts (nodes, events, state). Decisions (settle, waiting, state detection) belong to
  `TrailRuntime` on the host, never here.
- The Runner never unlocks the device: a device with a screen lock stays locked for its user.

## Vendored code

`app/src/main/java/app/vivaz/trail/runner/vendor/talkback` is a subset of TalkBack (Apache License 2.0): the
accessibility-focus and reading-order algorithms. `NOTICE.md` there lists the scope and upstream reference; each
file header names its origin and Trail's changes. Keep that header and `NOTICE.md` current when you change a file.
No copyleft code, ever.

## Tests

```sh
cd android && ./gradlew :app:testDebugUnitTest
```

JVM unit tests under `app/src/test` (JUnit 4, Robolectric for real `AccessibilityNodeInfo` trees). Behavior on a
device is proven through Trail itself: `verify-on-device` skill.
