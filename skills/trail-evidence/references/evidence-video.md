# Record and recover a video

Ask before recording, enabling sound, exporting, deleting or changing the `capture` toolset. Check for an existing recording. One video can run per device. Pin the device with `--device` or `deviceId`. With one started device, start a silent recording only if needed.

```sh
trail capture video start --app com.example.app --device-sound off --json
```

MCP `capture_screen` takes the following arguments for the same start.

```json
{"action":"start_video","applicationId":"com.example.app","deviceSound":false}
```

1. Save the `captureId` from the start result with device and start time. Record only the authorized steps. Stop your own recording on success, failure or interruption.
2. Replace `example-id` with that exact ID in `trail capture video stop example-id` or use `capture_screen` with `action` set to `stop_video` and `captureId`. Check finalization, duration and sound status. A sound setting alone cannot prove audible speech.
3. After a lost reply, check `trail capture show example-id` or `get_capture`. If the ID is missing, filter `list_captures` by device and compare type, time and app. Never assume the first result is yours. If identity is unclear, stop and report the uncertainty. Never repeat a start blindly.
4. With the screen reader on, the video keeps what it said (`captions`). The export draws it at the bottom and carries it as a subtitle track unless `--no-captions` (`captions` false). `trail screen-reader caption-panel on` also shows the reader's own caption strip in the picture where supported.
5. Review privacy before `transfer_capture` with `action` set to `export`. Keep originals local and share only approved, redacted evidence.

## Export a shorter copy

The CLI and MCP default to `original` timing. Use `smart` to trim idle sections, `accelerated` to play them at 4× or `highlights` to trim more of each pause while protecting interactions and failures. Sound is never cut: with recorded sound, only stretches where the picture is still and the sound is silent are edited. Use `--compact` (`compact`) independently to target a smaller file. Give edited and compact exports a new path.

For automatic selection, omit `--confirmed-pauses` (`confirmedPauses`). Trail looks for fresh evidence from the recorder that the foreground app was ready between completed interactions. `video.idleSections` lists the source ranges the default Smart preview skips. Use the export result for the changes actually applied. Older captures without this evidence keep their timing unless you supply confirmed pauses. A nonempty list replaces automatic selection. Trail checks the timeline and recorded frames in both cases.

To match Desktop sharing, use `--compact` in all three cases. When the recorder detected idle sections, Desktop defaults to Skip (`--mode smart`). Keep uses `--mode original` and Speed Up (4×) uses `--mode accelerated`.

Pauses can come from a person or an agent. Only mark a pause that the user identified or that you can confirm from a direct record on the recording clock. A still screen or missing frames cannot tell you why someone waited. Preserve loading, hangs, errors, transitions, speech and anything uncertain. Use milliseconds from the start of the original video. Each range includes its start and excludes its end. Pause options (`--confirmed-pauses`, `--restored`, `--failures`, `--sensitivity` and the millisecond settings) need a mode other than `original`; with `original` the export fails with `invalid_argument`.

Use `--sensitivity strict` (`sensitivity` set to `strict`) to require identical pixels throughout a candidate interval. The default `balanced` tolerates slight compression noise.

For example, if the user confirmed a pause from 2 to 15 seconds and wants to keep seconds 8 to 9 at normal speed, use the following command.

```sh
trail capture export example-id --mode smart --confirmed-pauses 2000-15000 --restored 8000-9000 --compact --json
```

The same request with `transfer_capture` takes these arguments.

```json
{"action":"export","captureId":"example-id","mode":"smart","confirmedPauses":[{"startMilliseconds":2000,"endMilliseconds":15000}],"restored":[{"startMilliseconds":8000,"endMilliseconds":9000}],"compact":true}
```

Repeat the range flags for multiple intervals. Repeat `--failures` (`failures` array) for known failure times. Trail keeps the full duration of gestures and screen reader speech even with `--no-captions` (`captions` false).

By default, Trail considers pauses of at least 2000 ms and keeps 500 ms at each end of an eligible pause. Highlights can use shorter margins. Trail keeps the 10 seconds before each failure by default.

To adjust these times, use `--minimum-pause-milliseconds` (`minimumPauseMilliseconds`) for the shortest pause, `--context-milliseconds` (`contextMilliseconds`) for each margin and `--before-failure-milliseconds` (`beforeFailureMilliseconds`) for the time before a failure.

Check `edits` before reporting a shorter video. Each entry pairs a source range with its output range. Equal output bounds mark a cut. An empty list means timing stayed unchanged. To restore a cut, export the same capture again with its source range in `restored`.

## Compare size and duration

Compare `sourceByteCount` (recorded video and audio files only) with `byteCount` (the exported file). Compare `sourceDurationMilliseconds` with `durationMilliseconds` separately. A shorter video can still be larger. If a source measurement is missing, leave that comparison open.

To isolate the effect of each option, export the same video with Original, Smart, Original with `--compact`, and Smart with `--compact`. Keep the codec, frame, touch highlights and captions the same. Compare each result to the Original export, which may itself differ in size from the recorded media.

When available, `allocatedByteCount` reports the allocation for the returned path. With `--output` this is the destination copy. Files can share blocks, so the allocation cannot tell you how much free space changed.

Repeating the same edited or compact export from the gallery can return the same recent MP4. For a separate copy, choose a new destination with `--output`. Keep the returned file intact.

## Review a recorded Scenario

When the capture includes Scenario activity, the export reports `scenarioSteps` even in `original` mode. Group by `runId`. Each step has a zero-based `index` and a `tool`. A run-level event can omit both. Check `outcome`, `partial` and `effectUncertain` before drawing conclusions. A partial video covers only part of the step. If the effect is uncertain, verify the device state before retrying.

Use `outputStartMilliseconds` and `outputEndMilliseconds` to review the exported video. Use `sourceStartMilliseconds` and `sourceEndMilliseconds` to find the same moment in the original. Missing Scenario data cannot establish that a run passed.
