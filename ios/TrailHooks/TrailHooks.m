// Trail iOS Simulator network proxy injector.
//
// Loaded into simulator apps via SIMCTL_CHILD_DYLD_INSERT_LIBRARIES, passed by Trail's
// native iOS provider to `xcrun simctl launch`. The dylib forces the app's networking stack to route
// through Trail's local mockttp proxy so HTTPS can be decrypted with the Trail CA.
//
// It is inert unless a config file (path in env TRAIL_PROXY_CONFIG) says
// {"enabled": true, "host": "...", "port": N}. Absent/disabled config => the app
// behaves exactly as if the dylib were not present. This is what makes it safe to
// keep injected on every launch and toggle capture on/off by rewriting the file
// (paired with an app relaunch, since NSURLSession reads proxy settings at launch).
//
// Two mechanisms, for coverage:
//   1) Interpose CFNetworkCopySystemProxySettings — the system proxy dictionary that
//      NSURLSession/CFNetwork consult when a session has no explicit proxy dict
//      (the common case, incl. React Native's default session).
//   2) Swizzle +[NSURLSessionConfiguration defaultSessionConfiguration] and
//      ephemeralSessionConfiguration to stamp connectionProxyDictionary directly,
//      covering apps that build sessions from those factories.
//   3) Swizzle +[NSURLSession sharedSession]: on iOS 27.2 the shared session goes through
//      neither (1) nor (2), so while capture is on it answers
//      one session built from the swizzled default configuration.

#import "TrailCameraHook.h"
#import "TrailMicrophoneInput.h"
#import "TrailHooksGate.h"

#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#import <objc/runtime.h>

// ---------------------------------------------------------------------------
// Config: read once at load, re-read lazily with a short mtime cache so a toggle
// followed by relaunch always picks up the latest state without a rebuild.
// ---------------------------------------------------------------------------

static NSString *gConfigPath = nil;
static NSString *gProxyHost = nil;   // nil => disabled
static long gProxyPort = 0;
static double gLastStatTime = 0;
static long gLastMtime = -1;

static void trail_reload_config(void) {
  if (!gConfigPath) {
    // Resolve o path na primeira chamada (fora do dyld init) — ver constructor.
    const char *cfg = getenv("TRAIL_PROXY_CONFIG");
    if (!cfg || !cfg[0]) return;
    gConfigPath = [[NSString alloc] initWithUTF8String:cfg];
  }
  // Throttle stat() to at most ~once per second.
  double now = CFAbsoluteTimeGetCurrent();
  if (now - gLastStatTime < 1.0) return;
  gLastStatTime = now;

  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *err = nil;
  NSDictionary *attrs = [fm attributesOfItemAtPath:gConfigPath error:&err];
  if (!attrs) { gProxyHost = nil; gLastMtime = -1; return; }
  long mtime = (long)[[attrs fileModificationDate] timeIntervalSince1970];
  if (mtime == gLastMtime) return; // unchanged since last parse
  gLastMtime = mtime;

  NSData *data = [NSData dataWithContentsOfFile:gConfigPath];
  if (!data) { gProxyHost = nil; return; }
  NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
  if (![cfg isKindOfClass:[NSDictionary class]]) { gProxyHost = nil; return; }

  BOOL enabled = [cfg[@"enabled"] boolValue];
  NSString *host = cfg[@"host"];
  long port = [cfg[@"port"] longValue];
  if (enabled && [host isKindOfClass:[NSString class]] && host.length > 0 && port > 0) {
    gProxyHost = [host copy];
    gProxyPort = port;
  } else {
    gProxyHost = nil;
  }
}

// Persistent capture handshake: writes `captureId`/`bundleId`/`pid` to the file the daemon
// reads to decide whether capture is REALLY active (it compares the pid with the foreground app).
//
// Warning: must not run in the constructor: it uses Foundation, and touching Foundation during dyld
// initialization HANGS the app's main thread (measured: `MT did not respond in time`, XCUITest
// tap/snapshot dying on timeout). So it runs once, at the first opportunity OUTSIDE the load:
// on a background queue armed by the constructor, or on the first hook call, whichever comes
// first (`dispatch_once` makes the second path free).
static void trail_write_handshake_once(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    if (!trail_gate_active()) return;
    @autoreleasepool {
      const char *cfg = getenv("TRAIL_PROXY_CONFIG");
      if (!cfg || !cfg[0]) return;
      NSString *configPath = [[NSString alloc] initWithUTF8String:cfg];
      NSData *data = [NSData dataWithContentsOfFile:configPath];
      NSError *error = nil;
      NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
      NSString *handshakePath = [config isKindOfClass:[NSDictionary class]] ? config[@"handshakePath"] : nil;
      NSString *captureId = [config isKindOfClass:[NSDictionary class]] ? config[@"captureId"] : nil;
      NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
      if (![handshakePath isKindOfClass:[NSString class]] || ![captureId isKindOfClass:[NSString class]] ||
          ![bundleId isKindOfClass:[NSString class]]) {
        return;
      }
      NSDictionary *handshake = @{
        @"captureId": captureId,
        @"bundleId": bundleId,
        @"pid": @([[NSProcessInfo processInfo] processIdentifier])
      };
      NSData *handshakeData = [NSJSONSerialization dataWithJSONObject:handshake options:0 error:&error];
      [handshakeData writeToFile:handshakePath options:NSDataWritingAtomic error:nil];
    }
  });
}

// Build a CFNetwork-style proxy dictionary pointing at the Trail proxy, or nil
// when capture is disabled.
static NSDictionary *trail_proxy_dictionary(void) {
  trail_write_handshake_once();
  trail_reload_config();
  if (!gProxyHost) return nil;
  return @{
    (__bridge NSString *)kCFNetworkProxiesHTTPEnable: @YES,
    (__bridge NSString *)kCFNetworkProxiesHTTPProxy: gProxyHost,
    (__bridge NSString *)kCFNetworkProxiesHTTPPort: @(gProxyPort),
    // HTTPS keys are not exported as CFNetwork constants on iOS; the literal keys
    // are what connectionProxyDictionary understands for CONNECT tunneling.
    @"HTTPSEnable": @YES,
    @"HTTPSProxy": gProxyHost,
    @"HTTPSPort": @(gProxyPort),
  };
}

// ---------------------------------------------------------------------------
// (1) Interpose CFNetworkCopySystemProxySettings.
// ---------------------------------------------------------------------------

static CFDictionaryRef trail_CFNetworkCopySystemProxySettings(void) {
  // The `__interpose` section is static: it applies to any process that loads the dylib,
  // including those the gate refused. Check the gate here too before acting.
  NSDictionary *dict = trail_gate_active() ? trail_proxy_dictionary() : nil;
  if (dict) {
    return (CFDictionaryRef)CFBridgingRetain([dict copy]);
  }
  // Disabled: call the real implementation directly. Under __DATA,__interpose, dyld skips
  // interposing calls originating from the interposing image itself; dlsym(RTLD_NEXT, ...)
  // on dyld4 re-applies interposing and returns this function again, causing infinite recursion.
  return CFNetworkCopySystemProxySettings();
}

__attribute__((used)) static struct {
  const void *replacement;
  const void *original;
} _trail_interpose_cfncsps
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)trail_CFNetworkCopySystemProxySettings,
        (const void *)CFNetworkCopySystemProxySettings};

// ---------------------------------------------------------------------------
// (2) Swizzle NSURLSessionConfiguration factory methods.
// ---------------------------------------------------------------------------

static IMP gOrigDefault = NULL;
static IMP gOrigEphemeral = NULL;

static NSURLSessionConfiguration *trail_apply_proxy(NSURLSessionConfiguration *config) {
  if (!trail_gate_active()) return config;
  NSDictionary *dict = trail_proxy_dictionary();
  if (config && dict) {
    config.connectionProxyDictionary = dict;
  }
  return config;
}

static NSURLSessionConfiguration *trail_default_config(id self, SEL _cmd) {
  NSURLSessionConfiguration *config =
      ((NSURLSessionConfiguration * (*)(id, SEL))gOrigDefault)(self, _cmd);
  return trail_apply_proxy(config);
}

static NSURLSessionConfiguration *trail_ephemeral_config(id self, SEL _cmd) {
  NSURLSessionConfiguration *config =
      ((NSURLSessionConfiguration * (*)(id, SEL))gOrigEphemeral)(self, _cmd);
  return trail_apply_proxy(config);
}

// (3) The shared session. While capture is on, one session built from the swizzled default
// configuration, built again when the proxy changes (the config is re-read at run time, so a
// session built once would keep sending to an old port); the previous one stays alive for the
// tasks it already runs. While capture is off, the real one.
static IMP gOrigShared = NULL;

static NSURLSession *trail_shared_session(id self, SEL _cmd) {
  NSDictionary *dict = trail_gate_active() ? trail_proxy_dictionary() : nil;
  if (!dict) {
    return ((NSURLSession * (*)(id, SEL))gOrigShared)(self, _cmd);
  }
  static NSURLSession *proxied = nil;
  static NSDictionary *proxiedFor = nil;
  static NSObject *lock = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lock = [NSObject new]; });
  @synchronized(lock) {
    if (!proxied || ![proxiedFor isEqualToDictionary:dict]) {
      proxied = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
      proxiedFor = [dict copy];
    }
    return proxied;
  }
}

static void trail_swizzle_nsurlsession(void) {
  Class cls = objc_getClass("NSURLSessionConfiguration");
  if (!cls) return;
  Class meta = object_getClass((id)cls);

  Method mDefault = class_getClassMethod(cls, @selector(defaultSessionConfiguration));
  if (mDefault) {
    gOrigDefault = method_getImplementation(mDefault);
    method_setImplementation(mDefault, (IMP)trail_default_config);
  }
  Method mEphemeral = class_getClassMethod(cls, @selector(ephemeralSessionConfiguration));
  if (mEphemeral) {
    gOrigEphemeral = method_getImplementation(mEphemeral);
    method_setImplementation(mEphemeral, (IMP)trail_ephemeral_config);
  }
  (void)meta;

  Class session = objc_getClass("NSURLSession");
  Method mShared = session ? class_getClassMethod(session, @selector(sharedSession)) : NULL;
  if (mShared) {
    gOrigShared = method_getImplementation(mShared);
    method_setImplementation(mShared, (IMP)trail_shared_session);
  }
}

// ---------------------------------------------------------------------------
// Entry point.
// ---------------------------------------------------------------------------

// Gate: with simulator-wide injection (`launchctl setenv`), EVERY process the simulator's launchd
// starts loads this dylib — 7 runtime daemons in addition to the app, as measured. Level 1
// (pure C, no Foundation) discards those daemons for free; level 2 (bundle-id allowlist)
// runs LAZILY, on the first hook call. Outside the allowlist the dylib stays inert: the network
// interpose and the swizzles consult `trail_gate_active()` and fall back to the original behavior.
//
// Warning: CONSTRUCTOR = PURE C. Foundation here HANGS the app's main thread (measured: the app came up with
// the main thread stuck, `MT did not respond in time`, and XCUITest tap/snapshot died on timeout).
__attribute__((constructor)) static void trail_proxy_init(void) {
  if (!trail_gate_is_user_app()) return;
  // objc_getClass/method_setImplementation are safe at load; Foundation/CF are not.
  trail_swizzle_nsurlsession();
  // Camera is the second feature of the SAME dylib: inert without `TRAIL_CAMERA_CONFIG`.
  trail_camera_install();
  if (getenv("TRAIL_MICROPHONE_CONFIG")) {
    trail_microphone_recorder_install();
    trail_microphone_engine_install();
  }
  // The handshake needs Foundation → moved off the load path onto a background queue. The block only
  // runs after dyld has released its locks, so the app's main thread is not what waits.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    trail_write_handshake_once();
    trail_camera_write_handshake_once();
  });
}
