# Camera and microphone input

Use `trail camera describe` for sources and activation requirements. Prefer a synthetic image. On iOS Simulator target the app that loads the hooks. On Android Emulator a source change or clear can wait for the next Trail boot if another launcher started it. Ask before any restart or webcam use.

```sh
trail camera set --app com.example.app --kind image --path /tmp/example.png
```

Replace the path with an approved absolute path. Open the app’s camera with permission, then run `trail camera confirm`. Android confirmation checks boot mode and source selection only. Verify what the app sees. Camera injection is for virtual devices. Use `trail camera clear` only to undo your own source when none was set before.

## Microphone

Use `trail microphone get` for supported sources, activity and recent changes. Select the Mac input only when the user asks. On iOS Simulator `host` routes the Mac's default input to the entire simulator. `--app` only scopes which app's recordings Trail tracks.

```sh
trail microphone set host --app com.example.app
```

Let the user answer access requests in iOS and macOS. Input activity alone does not prove audible sound. Use `trail microphone set off` to release your own selection; releasing it does not guarantee silence. Save file or speech selections with `trail microphone presets` and ask before deleting one.
