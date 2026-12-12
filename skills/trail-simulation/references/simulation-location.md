# Location and trips

Inspect `trail location get` and `trail location trip status`. Set and clear end a trip. Starting another replaces it. Other clients can control it. On an approved iOS Simulator with no active trip, test a short walk from a known origin.

```sh
trail location set --latitude 37.33 --longitude -122.03
trail location trip start --mode walk 37.34,-122.04
trail location trip status
```

Check for a known origin before starting. Use `control_location_trip` to pause, resume or stop your trip. Stopping does not restore the origin.

- Use `trail location clear` on iOS Simulator only when there was no prior override. Android Emulator can set a fix but cannot clear it. A reported fix may reflect Trail’s last setting.
- Physical iOS needs a mounted developer disk image and available location service. Physical Android needs mock location access and apps can detect the mock. Simulation can affect other apps. Obtain device-wide consent, respect confirmation and verify restoration after the session.
