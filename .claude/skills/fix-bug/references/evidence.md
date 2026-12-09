# Evidence for a bug fix

## Captures

- Window capture, never the whole screen: `screencapture -l <windowID>` on the Mac; `trail capture image` for a
  device screen. For an animation, a short recording with `trail capture video`.
- Same screen, same size, same language before and after. Note the OS version and the device.
- Accessibility-tree bug: attach the relevant part of `trail snapshot` before and after instead of a screenshot.

## Logs

- Only the relevant lines.
- Mask identifiers: UDIDs, serial numbers, e-mail addresses, names of people in a device name, local network IPs.

## Which app to use

Reproduce in a minimal app of your own (or any app you can share), never in a third-party app you cannot share, so the evidence can be repeated and contains
nothing that belongs to someone else.

## Physical devices

Keep screenshots, logs and trees of a physical device local unless they are masked. Prefer a simulator or an
emulator when the bug does not depend on hardware.
