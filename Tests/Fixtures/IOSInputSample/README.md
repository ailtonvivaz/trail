# Trail Input Sample

Minimal, controlled iOS Simulator fixture for input and synchronization acceptance tests. It is not
a product or a Runner: it exposes stable semantic targets, structural movement, an asynchronous
transition, a no-op, deliberate ambiguity and a surface for physical gestures. On launch it also
prepares typed UserDefaults and `Documents/trail-app-data.sqlite` in WAL mode with three deterministic
rows for the read-only App Data smoke test.

```sh
./build.sh /private/tmp/trail-input-sample
xcrun simctl install <udid> /private/tmp/trail-input-sample/TrailInputSample.app
xcrun simctl launch <udid> app.vivaz.trail.sample.input
```
