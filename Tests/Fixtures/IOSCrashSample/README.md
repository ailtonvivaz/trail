# Trail Crash Sample (iOS Simulator)

Minimal fixture for measuring crash capture end to end. It crashes on command, by launch argument
or through the buttons (`crash.<kind>`):

- `swift` — `fatalError` (swift_fatal + EXC_BREAKPOINT)
- `objc` — unhandled `NSException` (objc_exception)
- `segv` — write through an invalid pointer (EXC_BAD_ACCESS / SIGSEGV)
- `abort` — `abort()` (SIGABRT)
- `exit` — `exit(0)`, never a crash

```sh
./build.sh /private/tmp/trail-crash-sample
xcrun simctl install <udid> /private/tmp/trail-crash-sample/TrailCrashSample.app
xcrun simctl launch <udid> app.vivaz.trail.sample.crash --crash swift --after 2
```
