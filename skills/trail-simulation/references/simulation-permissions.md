# App permissions

Use `trail permissions list --app com.example.app --json` on iOS Simulator or Android. Inspect `settableStatuses` and `impacts` before `set_permission`. Ask before a change that restarts the app or SpringBoard. If camera access is declared, denial is supported and the user approves, use `trail permissions set --app com.example.app --kind camera --status denied`. Verify the returned status. Some Android groups are read-only. Reset affects the entire app and cannot reconstruct prior choices. Physical iOS has no permission provider.
