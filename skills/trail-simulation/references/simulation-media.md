# Camera and microphone input

Use `trail camera describe` for sources and activation requirements. Prefer a synthetic image. On iOS Simulator target the app that loads the hooks. On Android Emulator a source change or clear can wait for the next Trail boot if another launcher started it. Ask before any restart or webcam use.

```sh
trail camera set --app com.example.app --kind image --path /tmp/example.png
```

Replace the path with an approved absolute path. Open the app’s camera with permission, then run `trail camera confirm`. Android confirmation checks boot mode and source selection only. Verify what the app sees. Camera injection is for virtual devices. Use `trail camera clear` only to undo your own source when none was set before.

## Microphone

Simulate a file, speech or silence. Never select the Mac's microphone. Check supported sources with `trail microphone get`. Only iOS Simulator needs Trail Microphone. If Trail reports a missing driver, ask the user to run `trail microphone driver install` with administrator approval. If the simulator lost sound, ask before restarting it with `trail devices restart <device>`.

```sh
trail microphone set speech --app com.example.app --text "Hello"
```

Each recording by the app plays the audio from the start, after half a second of silence. The choice covers the entire device, including a speech recognizer recording for the app. The app still needs its own microphone permission. Check the history for a started and finished recording, then verify what the app did with the audio. Use `trail microphone set off` to restore the previous input.

## Sound output

While you use a simulator or an emulator, nobody hears it on the Mac. Videos still record its sound and the screen reader's phrases are still read, so leave it silent. When the person asks to hear it, run `trail sound unmute`: it lasts until you finish. `trail sound mute` undoes it. Only the person chooses the output and whether agents are heard. If `trail sound` says that silence needs the audio driver, ask them to run `trail microphone driver install`.
