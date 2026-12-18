# Test a display or reader setting

Ask before changing a device setting or enabling the `device` toolset. Inspect `trail accessibility settings --json` or `get_accessibility_settings`. Choose only supported keys and values from this device. A fast subset is insufficient for full restoration.

- Record the prior value, scope and expected disruption. Prefer one change at a time on a dedicated test target. Read back the applied value and recheck the foreground app.
- With larger text, check clipping, overlapping controls, scrolling to the final action and reader focus after layout changes. With increased contrast, inspect important text and disabled states. With reduced motion, check whether a transition still communicates its outcome. A setting alone cannot prove visual compliance.
- If approved, use `set_accessibility_settings` with `apply_setting` for one supported key. Restore only changes you own after checking that the current value is still yours. A full snapshot restore can overwrite other changes. Do not use it on a shared device without verifying ownership of every affected value.
- Read `trail screen-reader rate` where supported. VoiceOver uses a percentage and TalkBack a multiplier. Turning the reader off does not undo rate changes. Avoid changing the rate for a navigation test. `trail screen-reader caption-panel` reads or sets the reader's on-screen caption strip the same way; it covers the bottom edge.

On interruption, verify control and context before cleanup. Report any unresolved setting without trying to take over the device.
