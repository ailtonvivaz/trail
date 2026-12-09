---
name: verify-on-device
description: Proves a Trail change on a simulator or emulator with Trail itself. Builds your own trail and traild, runs them with your own TRAIL_HOME so an installed Trail is never touched, picks a device of your own, drives it step by step with trail devices, app, snapshot, tap, type, wait, screen image and logs (reading the screen before each action), collects before/after evidence and cleans up. Use when reproducing a bug on a device, checking that a fix or a feature works on a device, collecting evidence for a pull request, or whenever you would otherwise reach for simctl, adb or xcrun to drive a device.
---

# Verify on a device

The goal is a run someone else can repeat: your build of Trail, your device, steps decided from what the screen
shows, and evidence of the result. Copy this checklist into your notes:

```
- [ ] 1. trail and traild built from your tree
- [ ] 2. Own TRAIL_HOME; installed Trail untouched
- [ ] 3. A simulator or emulator of your own, started through Trail
- [ ] 4. A small app you control installed and launched
- [ ] 5. Each step: read the screen, act, check the response
- [ ] 6. Before/after evidence and the relevant log lines
- [ ] 7. Device and daemon you started are stopped
```

## 1. Build your own Trail

```sh
swift build --package-path Executables
BIN="$(swift build --package-path Executables --show-bin-path)"
"$BIN/trail" --version
```

Always call that `trail` by its path (`"$BIN/trail"`), never a `trail` on your `PATH`: that one belongs to an
installed Trail. The CLI starts the `traild` that sits next to it, so the daemon is your build too.

Android: the daemon installs the Android Runner from your tree and never runs Gradle itself. After a change under
`android/`, or the first time, package it: `cd android && ./gradlew :app:packageRunnerArtifact`.

## 2. Isolate the daemon

```sh
export TRAIL_HOME="$HOME/Library/Caches/trail-dev/<your-branch>"
"$BIN/trail" daemon start
"$BIN/trail" daemon status
```

- `TRAIL_HOME` holds the daemon's registry, settings and captures. With your own folder, your daemon never meets
  the one an installed Trail (or another worktree) runs, and never changes its settings.
- Keep it out of Desktop, Documents and Downloads: macOS asks for folder access there.
- Never stop, kill or replace a Trail you did not start. If something else is already driving a device, leave it.

## 3. Pick your own device

```sh
"$BIN/trail" devices list
"$BIN/trail" devices start "<your simulator or AVD name>"
export TRAIL_DEVICE="<device ID from the list>"
```

- Use a simulator or emulator you created for this work (Xcode or Android Studio). Never drive one another person
  or another agent is using; when in doubt, create a new one.
- Every device command takes `--device <ID, short reference, exact name or platform>`; `TRAIL_DEVICE` sets the
  default for the shell.
- Physical devices only when the behavior exists only on hardware (camera, sensors, a USB or Wi-Fi connection).
  Then use a device you own, never do anything destructive on one you don't (erase, uninstall, reset permissions,
  forget), and read what a `--confirm` command will do before you pass it.

## 4. Use an app you control

The repository has no sample apps in the tree yet. Use a small app of your own, built for the simulator (`.app`)
or emulator (`.apk`), or a stock app the platform ships (Settings, Contacts). Prefer an app you control: you can
make the exact screen the change needs, and the evidence carries nothing that belongs to someone else. Never a
third-party app with an account in it.

```sh
"$BIN/trail" app install path/to/MyApp.app --launch
"$BIN/trail" app launch com.example.myapp --relaunch
"$BIN/trail" app list
```

## 5. Drive it: read, act, check

Decide every step from what the screen shows. Read before you act, and read the action's response before the next
one. Never a blind script of taps, and never `simctl`, `adb` or `xcrun` to drive the device: those skip what you
are testing, and a reviewer cannot repeat them the same way.

```sh
"$BIN/trail" snapshot --app com.example.myapp          # one line per element: labels, roles, positions
"$BIN/trail" tap "Sign in" --completion settled        # by accessibility ID or visible text
"$BIN/trail" tap --at 0.5,0.9                          # or a normalized point, 0.0...1.0
"$BIN/trail" type "hello" "Message"                    # text, then the field (or --focused)
"$BIN/trail" fill "new value" "Name"                   # replace a field's whole value
"$BIN/trail" wait element appears "Done" --app com.example.myapp --timeout-ms 10000
"$BIN/trail" wait settled --app com.example.myapp
"$BIN/trail" logs --app com.example.myapp --seconds 60
```

- `snapshot` and `wait` read one app: `--app <bundle id or package>` is required.
- `--completion change|settled` makes the action wait for its effect and report it; the default only dispatches.
- An element query that matches more than once: narrow it with `--id`, `--label`, `--role` or `--index`.
- Add `--json` when you need the full result (`trail snapshot --json` is the canonical tree).
- `trail --help` and `trail <command> --help` list the rest: `swipe`, `scroll`, `press-button`, `home`, `back`,
  `app terminate`, `logs --follow`, `crash list`.
- An agent with an MCP client can use the same daemon through `"$BIN/trail" mcp` (same `TRAIL_HOME`); the tools
  are the same operations.

When the result surprises you, read the screen again before you change anything. Three unexpected results in a
row mean your model of the app is wrong: stop and look at the snapshot and the logs.

## 6. Collect evidence

Follow fix-bug's [references/evidence.md](../fix-bug/references/evidence.md):

```sh
"$BIN/trail" screen image ~/trail-evidence/before.png    # the device screen as a file
"$BIN/trail" snapshot --app com.example.myapp > ~/trail-evidence/before.txt
```

- Same screen, size and language before and after; note the OS version and device model.
- Device screen: `trail screen image <path>` (or `trail capture image --output <path>` to also keep it in your
  gallery). An animation: `trail capture video start`, then `trail capture video stop <id>`. A Mac window:
  `screencapture -l <windowID>`, never the whole screen.
- Accessibility bugs: the relevant part of `trail snapshot` before and after.
- Logs: only the relevant lines; mask UDIDs, serial numbers, e-mail addresses, people's names and local IPs. No
  personal data in any frame.

## 7. Clean up

Stop what you started, and only that:

```sh
"$BIN/trail" devices stop "$TRAIL_DEVICE"
"$BIN/trail" daemon stop
```

Leave other devices and any installed Trail as they were. Delete your `TRAIL_HOME` folder when you no longer need
its captures.

## Related skills

- `fix-bug`: reproduction, regression test and evidence for a fix.
- `add-feature`: a feature end to end.
- `write-tests`: live-device tests (`references/live-devices.md`) for a path only a device proves.
