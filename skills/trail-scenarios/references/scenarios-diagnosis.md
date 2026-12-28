# Diagnose a Scenario without repeating its effects

1. Separate a parse or validation failure from a Run failure. Confirm the schema version, indentation, tool, query keys, variable names and units at the reported line. Keep the original diagnostic.
2. If a reply is lost, preserve the Run ID and device. Use `trail scenario show <run-id>`, or MCP `get_scenario` with `operation` set to `read` and that `runId`. A wait deadline can expire while the Run continues. Never start a second copy to find out.
3. Find the last confirmed step and the first divergence. Record step ID or position, expected result, observed state, reason and permitted evidence. A later failure can be a consequence of the first.
   A step that passed keeps only the snapshot of the screen it already read (none when it read none); a failed step gets a fresh screenshot and snapshot. To record every step, run with `evidence: all` (CLI `--evidence all`), which is slower.
4. Recheck the intended app and item. For an ambiguous target, refine the query. For a covered target, inspect keyboard and overlays. For a timeout check readiness, scroll scope and whether the expected value ever appeared. Increased time cannot repair a wrong query.
5. If an action may have reached the app, reconcile the result before another attempt. A cancelled Run can retain prior effects. Reproduce from a known fixture only.

A validated file has passed syntax and schema checks. A passing Run proves the assertions that were actually encoded. State any part of the request that remains untested.
