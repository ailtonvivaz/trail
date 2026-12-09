// Activation gate of the Trail dylib.
//
// Why it exists: with simulator-wide injection (`launchctl setenv DYLD_INSERT_LIBRARIES`), the
// dylib is loaded by EVERY process the simulator's launchd starts — in testing, besides the
// target app, 7 runtime daemons (`managedappdistributiond`, `stickersd`, `mlhostd`,
// `iconservicesagent`…). The old assumption that "dyld drops DYLD_* for platform
// binaries" does NOT hold for the simulator's daemons.
//
// So the gate has TWO levels, from the cheapest to the most precise:
//   1. `trail_gate_is_user_app()` — pure C, no Foundation: looks at the path of the main executable
//      (`_NSGetExecutablePath`). A user app lives in `/Containers/Bundle/Application/`;
//      a runtime daemon lives in `RuntimeRoot/`. Cuts the 8+ processes per boot at no cost.
//   2. `trail_gate_bundle_allowed()` — only called when (1) passed: compares the process's
//      bundle-id with `TRAIL_HOOKS_BUNDLE_IDS` (canonical comma-separated list; `:` is still
//      accepted while an older Trail daemon is being replaced).
//      Absent/empty allowlist = no process is a target (fail-closed: a present injection
//      must not become "hook any app the user opens").

#ifndef TRAIL_GATE_H
#define TRAIL_GATE_H

#include <stdbool.h>

/** Level 1 (pure C): is the main image a simulator user app? */
bool trail_gate_is_user_app(void);

/**
 * Level 2: is the process's bundle-id in the `TRAIL_HOOKS_BUNDLE_IDS` allowlist?
 *
 * Warning: NEVER call from the dylib's constructor. It uses Foundation (`[NSBundle mainBundle]`), and touching
 * Foundation during dyld initialization HANGS the app's main thread — measured: the app came up
 * and XCTest reported `MT did not respond in time (lost the race to the busy flag)`, tap and
 * snapshot died on timeout. Use `trail_gate_active()`, which resolves this on the FIRST
 * call of a swizzled method (by then the app is running and dyld has released its locks).
 */
bool trail_gate_bundle_allowed(void);

/**
 * Full gate, resolved ONCE (dispatch_once) and cached: level 1 (pure C) + level 2
 * (allowlist). Called from inside the hooks, never from the constructor.
 */
bool trail_gate_active(void);

#endif
