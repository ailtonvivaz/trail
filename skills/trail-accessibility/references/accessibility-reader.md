# Inspect and traverse with the reader

## Inspect structure

```sh
trail app context
trail accessibility tree --app com.example.app
trail screen-reader status
```

`get_accessibility_tree` with operation `tree` shows roles, labels, values, hints, traits and reading order where observed. Check that each control is identifiable and usable, including duplicates, groups and covered targets. Missing observations are unknown. The automation snapshot and predicted order cannot prove focus or speech.

## Traverse with the reader

Use the reader already running. If none is running and one is available, turn it on once with `trail screen-reader on`. Start at a known point. Read without moving, then advance one stop at a time.

```sh
trail screen-reader read cursor
trail screen-reader read speech --json
trail screen-reader do next
```

MCP `get_screen_reader` reads the cursor without navigation.

```json
{"operation":"read","read":"cursor"}
```

- Use `perform_screen_reader_action` with operation `do` and command `next` or `previous`. Compare each cursor with the intended control and the returned `utterances`. Inspect speech since the previous `next` mark to avoid attributing older phrases to this step. A missing utterance leaves speech unverified. An app announcement alone cannot prove delivery.
- Verify focus before `activate` and verify the destination afterwards. Drive the reader with `do` commands; use touches only when the touch itself is under test (exploring by touch, a target's hit area). With the reader on, every touch reaches it as a finger: `tap` moves its focus to the element; `double-tap` on an element touches it first, then double taps, so the reader activates that element on every device; a `swipe` of up to 400 ms (the default is 300) reaches it as a person's swipe, and a longer one explores. To activate an element, double tap the element, not a point: a double tap at a point activates the focused element on a device and the element under the finger on the iOS Simulator. Direct cursor movement skips traversal and cannot prove reachability. Check each operation on physical devices. A physical iPhone can read announcements but may omit the app ID. On Android check TalkBack availability first.
- Use `first` or `last` for a boundary check. `scrollUp`, `scrollDown`, `scrollLeft` and `scrollRight` move the viewport. Check newly reachable items and the return path. `escape` can leave a dialog. Verify focus returns to the right control.
- A `focusMoved` effect alone cannot prove a particular destination. `screenChanged` requires checking the new owner and state. `spoke` can occur without movement. `none` can mean a boundary or a missed action. A missing effect is unknown.
- Use `longPress` or `magicTap` only with a known effect. A direct `move` can diagnose a skipped stop. On physical iOS it depends on the version and host touch support.
- Report the path, first skipped or repeated stop, actual focus and redacted speech separately. Restore only a setting you changed when the prior value is known, unchanged by others and supported. Check status again.
