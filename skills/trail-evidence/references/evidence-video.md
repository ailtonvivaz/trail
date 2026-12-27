# Record and recover a video

The MCP tools are in the `capture` toolset. Check for an existing recording. One video can run per device. Pin the device with `--device` or `deviceId`. With one device in use, start a silent recording only if needed.

```sh
trail capture video start --app com.example.app --device-sound off --json
```

MCP `capture_screen` takes the following arguments for the same start.

```json
{"action":"start_video","applicationId":"com.example.app","deviceSound":false}
```

1. Save the `captureId` from the start result with device and start time. Record only the steps of the test. Stop your own recording on success, failure or interruption.
2. Replace `example-id` with that exact ID in `trail capture video stop example-id` or use `capture_screen` with `action` set to `stop_video` and `captureId`. Check finalization, duration and sound status. A sound setting alone cannot prove audible speech.
3. After a lost reply, check `trail capture show example-id` or `get_capture`. If the ID is missing, filter `list_captures` by device and compare type, time and app. Never assume the first result is yours. If identity is unclear, stop and report the uncertainty. Never repeat a start blindly.
4. Trail records screen reader speech as captions. Exports show captions at the bottom of the video and include a subtitle track. On Windows and Linux, exports from a physical iPhone include only the track. Turn on subtitles in the player to see it. To omit captions, use `--no-captions` or set `captions` to `false`. Where supported, `trail screen-reader caption-panel on` also shows the reader's own panel on screen.
5. The export skips stretches of 2 s or more where the screen stood still in silence, keeping 0.5 s at each end; sound is never cut. Use `--pauses keep` (`pauses` `keep`) for the full length. `stillStretches` in the video lists them.
6. Review privacy before `transfer_capture` with `action` set to `export`. Keep originals local and share only approved, redacted evidence.
