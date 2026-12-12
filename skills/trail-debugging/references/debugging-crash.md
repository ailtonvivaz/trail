# Crash or hang

```sh
trail app context
trail logs --app com.example.app --seconds 30 --limit 50
trail crash list --app com.example.app --since 2m
```

Use `get_logs` for bounded backfill. Match app, build, device and time. For `application_crashed` or `application_not_responding` use the returned `crashId` with `get_crash`. A provisional report may need `waitSeconds`. Distinguish an exception from an Android ANR, where the main thread can still be alive. A transport error alone proves neither. Preserve the relevant frames before an authorized relaunch.
