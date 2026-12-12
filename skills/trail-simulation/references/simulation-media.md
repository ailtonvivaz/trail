# Camera input

Use `trail camera describe` for sources and activation requirements. Prefer a synthetic image. On iOS Simulator target the app that loads the hooks. On Android Emulator a source change or clear can wait for the next Trail boot if another launcher started it. Ask before any restart or webcam use.

```sh
trail camera set --app com.example.app --kind image --path /tmp/example.png
```

Replace the path with an approved absolute path. Open the app’s camera with permission, then run `trail camera confirm`. Android confirmation checks boot mode and source selection only. Verify what the app sees. Camera injection is for virtual devices. Use `trail camera clear` only to undo your own source when none was set before.
