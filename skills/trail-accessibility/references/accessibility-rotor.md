# Navigate by heading, link or control

Use a running, authorized reader. Inspect operation availability and start from a known position. The available categories depend on the screen and reader settings.

| Command | VoiceOver and TalkBack |
| --- | --- |
| `rotorNext`, `rotorPrevious` | Select the next or previous rotor option or reading control. |
| `rotorDown`, `rotorUp` | Act within the selected category. These can also adjust a value or a reader setting. |

## Check headings

1. List the sections a user needs, including visual titles missing the `heading` trait. Record the starting cursor and known category. Read the current speech mark.
2. If a category change is approved, take one step with `trail screen-reader do rotorNext`. Check the cursor and fresh feedback. Never assume a fixed category order. Stop on repetition, loss of context or an agreed step limit.
3. Only after confirming Headings, try `trail screen-reader do rotorDown` once. Check the actual destination and phrase. Repeat while reaching new sections. Use `rotorUp` to verify reverse travel. Compare with ordinary linear traversal.
4. Report missing, repeated or unexpected stops, including any limit on coverage. Restore a known prior category only if you still control it and can verify it.

MCP `perform_screen_reader_action` can request one category change.

```json
{"operation":"do","command":"rotorNext"}
```

## What can be confirmed

- iOS Simulator can expose `cursor.rotor`. A changed category can produce `spoke` with no transcribed phrase.
- A physical iPhone can send the command without exposing the selected category in its log. An absent effect leaves the result unknown.
- TalkBack uses reading controls. Its cursor omits `rotor`. Check fresh spoken feedback where available.

Never use up or down to discover an unknown selection. If the active control is speech rate, the action may change the user’s settings. Ask the user to verify the category or report this path as unverified.
