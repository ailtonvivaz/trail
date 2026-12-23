# Camera and microphone input

Use `trail camera describe` for sources and activation requirements. Prefer a synthetic image. On iOS Simulator target the app that loads the hooks. On Android Emulator a source change or clear can wait for the next Trail boot if another launcher started it. Ask before any restart or webcam use.

```sh
trail camera set --app com.example.app --kind image --path /tmp/example.png
```

Replace the path with an approved absolute path. Open the app’s camera with permission, then run `trail camera confirm`. Android confirmation checks boot mode and source selection only. Verify what the app sees. Camera injection is for virtual devices. Use `trail camera clear` only to undo your own source when none was set before.

## Microphone

Simulate a file, speech or silence, or play a real input of the Mac with `trail microphone set host` (`--input` picks one). The host source carries the sound around the person: tell them first. Check supported sources with `trail microphone get`. Only iOS Simulator needs Trail Microphone. If Trail reports a missing driver, ask the user to run `trail microphone driver install` with administrator approval. If the simulator lost sound, ask before restarting it with `trail devices restart <device>`.

```sh
trail microphone set speech --app com.example.app --text "Hello"
```

Each recording by the app plays the audio from the start, after half a second of silence. The choice covers the entire device, including a speech recognizer recording for the app. The app still needs its own microphone permission. Check the history for a started and finished recording, then verify what the app did with the audio. Use `trail microphone set off` to restore the previous input.

## Sound output

While you use a simulator or an emulator, nobody hears it on the Mac. Videos still record its sound and the screen reader's phrases are still read, so leave it silent. When the person asks to hear it, run `trail sound unmute` after your first action on the device: it lasts until you finish. `trail sound mute` undoes it. `trail sound output system`, or an id from `trail sound status`, chooses where the device plays; `trail sound agents hear` lets it be heard while an agent uses it and `trail sound agents mute` silences it again. Both choices stay with the device after you finish, so make them only when the person asks. If `trail sound` says that silence needs the audio driver, ask them to run `trail microphone driver install`.
