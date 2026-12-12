# Language, region and time

Use a dedicated test device and synthetic data. Inspect `trail regional get --json` or `get_regional_settings`. Record the current values, automatic settings and foreground app. Confirm that the change and its reversal are supported. Ask before enabling the device toolset or applying a change.

Preview a language change without applying it.

```sh
trail regional set --language en-US --dry-run
```

Review the reported impact. iOS can restart the home screen and reopen the app. A physical iPhone accepts one language and its time zone is read-only through Trail. Android derives region from language. A time shown in the status bar cannot establish a changed application clock.

After an approved change, verify device state, foreground app, localized labels and a representative formatted date or amount. Recheck layout and reader language. Restore only your own changes and confirm both the device and app again. Do not guess the previous automatic mode.
