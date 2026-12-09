# Android Emulator crash fixtures — SYNTHESIZED

These files are **synthesized**, not captured: written on 2026-11-08 from Android's documented `logcat
-v threadtime`, debuggerd and `dumpsys dropbox --print` layouts, using the sample app's Crash
fixture (`CrashScreen.kt`). Pids, times, addresses and build ids are made up; each dropbox `(text, N bytes)` is the exact byte length of its body (the parser delimits bodies by it).

Replace them with real captures (T-11) from the Android Emulator: `adb logcat -v threadtime -d -b
crash -b main -b system -s AndroidRuntime:E libc:F DEBUG:F ActivityManager:I` and `adb shell
dumpsys dropbox --print data_app_crash data_app_native_crash data_app_anr SYSTEM_TOMBSTONE`.

- `logcat-java-exception.txt` — `FATAL EXCEPTION` in the crash buffer, then ActivityManager's `has died`.
- `logcat-native-signal.txt` — `libc` `Fatal signal`, `has died`, then debuggerd's block (seconds later).
- `dropbox.txt` — `data_app_crash`, `data_app_native_crash`, `SYSTEM_TOMBSTONE` and `data_app_anr` entries.
