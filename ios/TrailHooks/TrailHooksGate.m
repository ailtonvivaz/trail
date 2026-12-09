#import "TrailHooksGate.h"

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void trail_gate_debug_write(const char *line) {
  const char *path = getenv("TRAIL_HOOKS_DEBUG_MARKER");
  if (!path || !path[0]) return;
  FILE *file = fopen(path, "a");
  if (!file) return;
  fputs(line, file);
  fputc('\n', file);
  fclose(file);
}

// Level 1 — pure C, no Foundation, no allocation. Runs in every simulator process the
// launchd starts, so it must be negligible.
bool trail_gate_is_user_app(void) {
  // Warning: `_dyld_get_image_name(0)` does NOT work here: in the constructor of an INSERTED dylib, index
  // 0 is the inserted dylib itself (measured — every process reported the libTrailHooks path).
  // `_NSGetExecutablePath` returns the main executable, which is what we need to classify.
  char path[4096];
  uint32_t size = (uint32_t)sizeof(path);
  if (_NSGetExecutablePath(path, &size) != 0) {
    trail_gate_debug_write("<exec-path-unavailable>");
    return false;
  }
  trail_gate_debug_write(path);
  // App installed in the simulator: .../data/Containers/Bundle/Application/<uuid>/App.app/App
  if (strstr(path, "/Containers/Bundle/Application/") != NULL) return true;
  // Runtime daemon/binary: .../Profiles/Runtimes/iOS X.simruntime/.../RuntimeRoot/...
  return false;
}

/**
 * Opt-in diagnostic: with `TRAIL_HOOKS_DEBUG_MARKER=<file>`, each process that passes
 * level 1 (user app) records whether it became active or was refused. It exists because
 * simulator-wide injection is invisible by nature — without it, "did the dylib act on the right app?" is faith. Processes
 * refused at level 1 (daemons) write nothing: level 1 has to stay cheap.
 */
static void trail_gate_debug_marker(const char *verdict, NSString *bundleId) {
  const char *path = getenv("TRAIL_HOOKS_DEBUG_MARKER");
  if (!path || !path[0]) return;
  NSString *line = [NSString stringWithFormat:@"%s\t%@\n", verdict, bundleId ?: @"<none>"];
  FILE *file = fopen(path, "a");
  if (!file) return;
  fputs([line UTF8String], file);
  fclose(file);
}

bool trail_gate_bundle_allowed(void) {
  const char *raw = getenv("TRAIL_HOOKS_BUNDLE_IDS");
  // Fail-closed: without an allowlist, the present dylib acts on no one. Simulator-wide injection without
  // this rule would hook any app the user opened by hand.
  if (!raw || !raw[0]) {
    trail_gate_debug_marker("skip-no-allowlist", nil);
    return false;
  }

  @autoreleasepool {
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    if (bundleId.length == 0) {
      trail_gate_debug_marker("skip-no-bundle", nil);
      return false;
    }
    // The Swift coordinator writes a canonical comma-separated allowlist. Accept ':' too so a
    // running app launched by an older Trail build remains safely scoped during an upgrade.
    NSString *normalized =
        [[NSString stringWithUTF8String:raw] stringByReplacingOccurrencesOfString:@":"
                                                                     withString:@","];
    NSArray<NSString *> *allowed = [normalized componentsSeparatedByString:@","];
    for (NSString *candidate in allowed) {
      NSString *trimmed =
          [candidate stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
      if (trimmed.length > 0 && [trimmed isEqualToString:bundleId]) {
        trail_gate_debug_marker("active", bundleId);
        return true;
      }
    }
    trail_gate_debug_marker("skip", bundleId);
    return false;
  }
}

bool trail_gate_active(void) {
  // Resolved on the first hook call, not at load: Foundation in the constructor deadlocks the
  // main thread (see TrailHooksGate.h). `dispatch_once` keeps the cost near zero afterwards.
  static bool active = false;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    active = trail_gate_is_user_app() && trail_gate_bundle_allowed();
  });
  return active;
}
