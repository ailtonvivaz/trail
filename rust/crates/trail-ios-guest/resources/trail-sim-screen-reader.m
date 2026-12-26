// Trail's VoiceOver helper: a resident guest tool inside one iOS Simulator.
//
// Started once per Session with `simctl spawn` and kept alive. It reads one JSON request per line on
// standard input and writes one JSON answer per line on standard output; the first line says it is
// ready. Standard input closing (the daemon went away) ends it.
//
// It reaches the VoiceOver server (`AXVoiceOverServer`) and `libAccessibility`; both answer only a
// client carrying `com.apple.accessibility.api`, embedded in `__TEXT,__entitlements` at link time.
// Private symbols are resolved at runtime: a missing class or selector is an answer, never a crash.
//
// Argument: an owner token (the daemon's data directory); one helper per Simulator and owner.
//
// Every answer carries `instance` (this process id). After VoiceOver goes off once this helper has
// talked to its server, every server request answers `stale`: the daemon starts a fresh helper.
//
// Requests (`op`):
//   status                      {enabled, server, stale}
//   enabled                     reads the setting without calling the VoiceOver server
//   restoreAppAccess            {restored}: resume app accessibility for the host tree, leaving VoiceOver off
//   enable / disable            {enabled, previous}; enable first marks the "VoiceOver gestures"
//                               alert as read, or it holds the cursor until a reboot
//   commands {names:[…]}        {supported:[…]}: which VOSCommand names this runtime has
//   command {name}              {handled}: triggerEventCommand: with the command's event name
//   cursor                      {frame?, label?, pid?, bundleID?, rotor?}
//   press / longPress           {performed}: on the element under VoiceOver's cursor
//   speechRate                  {rate}: VoiceOver's speaking rate, 0...1 (its Settings slider; 0.5 is the
//                               default), by -[AXSettings voiceOverSpeakingRate]; works with VoiceOver off
//   setSpeechRate {rate}        {rate}: writes it (-[AXSettings setVoiceOverSpeakingRate:]) and reads it back
//   captionPanel                {shown}: whether VoiceOver's Caption Panel shows what it says, by
//                               -[VOSSettingsHelper valueForSettingsItem:] with +[VOSSettingsItem CaptionPanel];
//                               works with VoiceOver off
//   setCaptionPanel {shown}     {shown}: writes it (-[VOSSettingsHelper setValue:forSettingsItem:]) and reads it back
//
// Speech is not read here: the daemon reads it from VoiceOver's own log (`vot`), whole and with its origin.
// A background thread only watches VoiceOver's on/off flag every 50 ms, so a helper whose server went away
// answers `stale` (a short off-and-on between two requests would otherwise go unseen).
//
// Never call -[AXElement setAssistiveTechFocused:] from here: it takes the app down.

#import <Foundation/Foundation.h>
#include <CoreGraphics/CGGeometry.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <unistd.h>

// libproc is in the simulator's libSystem but its header is not in the iOS SDK.
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

static NSString *const kHelperName = @"trail-sim-screen-reader";

/// Answers share stdout one whole line at a time.
static NSObject *outputLock;

static void emit(NSDictionary *object) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
  if (!data) data = [@"{\"ok\":false,\"error\":\"unserializable answer\"}" dataUsingEncoding:NSUTF8StringEncoding];
  @synchronized(outputLock) {
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
  }
}

static NSDictionary *failure(NSString *message) { return @{@"ok" : @NO, @"error" : message ?: @"unknown"}; }

static void *accessibilityLibrary(void) {
  static void *handle;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/VoiceOverServices.framework/VoiceOverServices", RTLD_NOW);
  });
  return handle;
}

static int (*voiceOverGetter(void))(void) {
  void *handle = accessibilityLibrary();
  return handle ? (int (*)(void))dlsym(handle, "_AXSVoiceOverTouchEnabled") : NULL;
}

// The server connection belongs to the VoiceOver run it was made in: once VoiceOver goes off after
// this helper talked to it, the connection stays dead even when VoiceOver comes back (commands come
// back unhandled). `stale` makes every server request refuse, so the daemon starts a fresh helper.
static BOOL serverTouched;
static volatile BOOL stale;
static int lastEnabled = -1;

static id voiceOverServer(void) {
  int (*enabled)(void) = voiceOverGetter();
  if (enabled && enabled() != 0) serverTouched = YES;
  Class cls = NSClassFromString(@"AXVoiceOverServer");
  SEL selector = NSSelectorFromString(@"server");
  if (!cls || ![cls respondsToSelector:selector]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(cls, selector);
}

static id serverCall(NSString *selectorName) {
  id server = voiceOverServer();
  SEL selector = NSSelectorFromString(selectorName);
  if (!server || ![server respondsToSelector:selector]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(server, selector);
}

/// The server answers a reachable VoiceOver with an array (maybe empty) and nil otherwise.
static BOOL serverReachable(void) {
  return [serverCall(@"lastSpokenPhrases") isKindOfClass:NSArray.class];
}

static NSDictionary *status(BOOL checkServer) {
  int (*getter)(void) = voiceOverGetter();
  if (!getter) return failure(@"_AXSVoiceOverTouchEnabled is not available");
  BOOL enabled = getter() != 0;
  return @{
    @"ok" : @YES, @"enabled" : @(enabled), @"server" : @(checkServer && enabled && !stale && serverReachable()), @"stale" : @(stale)
  };
}

// VoiceOver's speaking rate lives in -[AXSettings voiceOverSpeakingRate] (AccessibilityUtilities,
// float 0...1). _AXSVoiceOverTouchSpeakingRate reads the same, but _AXSVoiceOverTouchSetSpeakingRate
// is a deliberate no-op ("Using invalid setter for rate"), so writes go through AXSettings.
static id accessibilitySettings(void) {
  accessibilityLibrary();
  Class cls = NSClassFromString(@"AXSettings");
  SEL shared = NSSelectorFromString(@"sharedInstance");
  if (!cls || ![cls respondsToSelector:shared]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(cls, shared);
}

/// AXSettings learns of a change made by another process (Settings, the rotor) by a notification
/// delivered on the main run loop, which the request loop never runs: drain it first, or the read
/// keeps the value this helper saw first.
static void deliverPendingNotifications(void) {
  while (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true) == kCFRunLoopRunHandledSource) {
  }
}

static NSDictionary *speechRate(void) {
  deliverPendingNotifications();
  id settings = accessibilitySettings();
  SEL getter = NSSelectorFromString(@"voiceOverSpeakingRate");
  if (![settings respondsToSelector:getter]) return failure(@"-[AXSettings voiceOverSpeakingRate] is not available");
  return @{@"ok" : @YES, @"rate" : @(((float (*)(id, SEL))objc_msgSend)(settings, getter))};
}

static NSDictionary *setSpeechRate(id value) {
  id settings = accessibilitySettings();
  SEL getter = NSSelectorFromString(@"voiceOverSpeakingRate");
  SEL setter = NSSelectorFromString(@"setVoiceOverSpeakingRate:");
  if (![settings respondsToSelector:getter] || ![settings respondsToSelector:setter]) {
    return failure(@"-[AXSettings (set)voiceOverSpeakingRate] is not available");
  }
  if (![value isKindOfClass:NSNumber.class]) return failure(@"setSpeechRate needs rate");
  float rate = [value floatValue];
  if (!(rate >= 0 && rate <= 1)) return failure(@"rate must be between 0 and 1");
  ((void (*)(id, SEL, float))objc_msgSend)(settings, setter, rate);
  float (*read)(id, SEL) = (float (*)(id, SEL))objc_msgSend;
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
  while (fabsf(read(settings, getter) - rate) > 0.001f && deadline.timeIntervalSinceNow > 0) {
    [NSThread sleepForTimeInterval:0.02];
  }
  return @{@"ok" : @YES, @"rate" : @(read(settings, getter))};
}

// VoiceOver's Caption Panel is a VoiceOverServices settings item, not an AXSettings property: the
// Settings switch goes through VOSSettingsHelper, and so does this.
static id captionPanelItem(id *helper) {
  dlopen("/System/Library/PrivateFrameworks/VoiceOverServices.framework/VoiceOverServices", RTLD_NOW);
  Class itemClass = NSClassFromString(@"VOSSettingsItem");
  Class helperClass = NSClassFromString(@"VOSSettingsHelper");
  SEL item = NSSelectorFromString(@"CaptionPanel");
  SEL shared = NSSelectorFromString(@"sharedInstance");
  if (![itemClass respondsToSelector:item] || ![helperClass respondsToSelector:shared]) return nil;
  *helper = ((id (*)(id, SEL))objc_msgSend)(helperClass, shared);
  if (![*helper respondsToSelector:NSSelectorFromString(@"valueForSettingsItem:")]
      || ![*helper respondsToSelector:NSSelectorFromString(@"setValue:forSettingsItem:")]) {
    return nil;
  }
  return ((id (*)(id, SEL))objc_msgSend)(itemClass, item);
}

static id captionPanelValue(id helper, id item) {
  return ((id (*)(id, SEL, id))objc_msgSend)(helper, NSSelectorFromString(@"valueForSettingsItem:"), item);
}

static NSDictionary *captionPanel(void) {
  deliverPendingNotifications();
  id helper = nil;
  id item = captionPanelItem(&helper);
  if (!item) return failure(@"VOSSettingsHelper CaptionPanel is not available");
  id value = captionPanelValue(helper, item);
  if (![value isKindOfClass:NSNumber.class]) return failure(@"VoiceOver's Caption Panel value is not a number");
  return @{@"ok" : @YES, @"shown" : @([value boolValue])};
}

static NSDictionary *setCaptionPanel(id value) {
  if (![value isKindOfClass:NSNumber.class]) return failure(@"setCaptionPanel needs shown");
  id helper = nil;
  id item = captionPanelItem(&helper);
  if (!item) return failure(@"VOSSettingsHelper CaptionPanel is not available");
  BOOL shown = [value boolValue];
  ((void (*)(id, SEL, id, id))objc_msgSend)(helper, NSSelectorFromString(@"setValue:forSettingsItem:"), @(shown), item);
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
  while ([captionPanelValue(helper, item) boolValue] != shown && deadline.timeIntervalSinceNow > 0) {
    deliverPendingNotifications();
    [NSThread sleepForTimeInterval:0.02];
  }
  return @{@"ok" : @YES, @"shown" : @([captionPanelValue(helper, item) boolValue])};
}

static NSDictionary *setEnabled(BOOL enabled) {
  void *handle = accessibilityLibrary();
  int (*getter)(void) = voiceOverGetter();
  void (*setter)(int) = handle ? (void (*)(int))dlsym(handle, "_AXSVoiceOverTouchSetEnabled") : NULL;
  if (!getter || !setter) return failure(@"_AXSVoiceOverTouch(Set)Enabled is not available");
  if (enabled) {
    void (*readGestures)(int) =
        (void (*)(int))dlsym(handle, "_AXSVoiceOverTouchSetUserHasReadNoHomeButtonGestureDescription");
    if (readGestures) readGestures(1);
  }
  BOOL previous = getter() != 0;
  setter(enabled ? 1 : 0);
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
  while ((getter() != 0) != enabled && deadline.timeIntervalSinceNow > 0) {
    [NSThread sleepForTimeInterval:0.02];
  }
  return @{@"ok" : @YES, @"enabled" : @(getter() != 0), @"previous" : @(previous)};
}

static NSDictionary *restoreAppAccess(void) {
  void *handle = accessibilityLibrary();
  int (*voiceOver)(void) = voiceOverGetter();
  int (*enabled)(void) = handle ? dlsym(handle, "_AXSApplicationAccessibilityEnabled") : NULL;
  void (*setEnabled)(int) = handle ? dlsym(handle, "_AXSApplicationAccessibilitySetEnabled") : NULL;
  if (!setEnabled && handle) setEnabled = dlsym(handle, "_AXSSetApplicationAccessibilityEnabled");
  if (!voiceOver || !enabled || !setEnabled) {
    return failure(@"Application accessibility is not available");
  }
  deliverPendingNotifications();
  if (voiceOver() || enabled()) return @{@"ok": @YES, @"restored": @NO};
  setEnabled(1);
  return @{@"ok": @YES, @"restored": @(enabled() != 0)};
}

static NSDictionary *supportedCommands(NSArray *names) {
  Class cls = NSClassFromString(@"VOSCommand");
  NSMutableArray *supported = [NSMutableArray array];
  for (id name in names) {
    if (![name isKindOfClass:NSString.class]) continue;
    if (cls && [cls respondsToSelector:NSSelectorFromString(name)]) [supported addObject:name];
  }
  BOOL triggers = [voiceOverServer() respondsToSelector:NSSelectorFromString(@"triggerEventCommand:")];
  return @{@"ok" : @YES, @"supported" : triggers ? supported : @[]};
}

static NSDictionary *triggerCommand(NSString *name) {
  if (![name isKindOfClass:NSString.class]) return failure(@"name required");
  Class cls = NSClassFromString(@"VOSCommand");
  SEL factory = NSSelectorFromString(name);
  if (!cls || ![cls respondsToSelector:factory]) return failure(@"unknown command");
  id server = voiceOverServer();
  SEL trigger = NSSelectorFromString(@"triggerEventCommand:");
  if (![server respondsToSelector:trigger]) return failure(@"the VoiceOver server is unavailable");
  id command = ((id (*)(id, SEL))objc_msgSend)(cls, factory);
  SEL eventName = NSSelectorFromString(@"votEventCommandName");
  if (![command respondsToSelector:eventName]) return failure(@"the command has no event name");
  id event = ((id (*)(id, SEL))objc_msgSend)(command, eventName);
  BOOL handled = ((BOOL (*)(id, SEL, id))objc_msgSend)(server, trigger, event);
  return @{@"ok" : @YES, @"handled" : @(handled)};
}

/// The AXElement under VoiceOver's cursor, or nil when the cursor is on nothing.
static id cursorElement(void) {
  id data = serverCall(@"currentFocusedElement");
  Class cls = NSClassFromString(@"AXElement");
  SEL selector = NSSelectorFromString(@"elementWithData:");
  if (!data || !cls || ![cls respondsToSelector:selector]) return nil;
  return ((id (*)(id, SEL, id))objc_msgSend)(cls, selector, data);
}

static id elementObject(id element, NSString *selectorName) {
  SEL selector = NSSelectorFromString(selectorName);
  if (![element respondsToSelector:selector]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(element, selector);
}

static NSDictionary *cursor(void) {
  id server = voiceOverServer();
  if (!server) return failure(@"the VoiceOver server is unavailable");
  NSMutableDictionary *answer = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"ok"];
  SEL frameSelector = NSSelectorFromString(@"currentCursorFrame");
  if ([server respondsToSelector:frameSelector]) {
    CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(server, frameSelector);
    if (frame.size.width > 0 && frame.size.height > 0) {
      answer[@"frame"] = @{
        @"x" : @(frame.origin.x), @"y" : @(frame.origin.y),
        @"width" : @(frame.size.width), @"height" : @(frame.size.height),
      };
    }
  }
  id rotor = serverCall(@"currentRotorName");
  if ([rotor isKindOfClass:NSString.class]) answer[@"rotor"] = rotor;
  id element = cursorElement();
  if (element) {
    id label = elementObject(element, @"label");
    if ([label isKindOfClass:NSString.class]) answer[@"label"] = label;
    SEL pid = NSSelectorFromString(@"pid");
    if ([element respondsToSelector:pid]) answer[@"pid"] = @(((int (*)(id, SEL))objc_msgSend)(element, pid));
    id bundle = elementObject(elementObject(element, @"application"), @"bundleId");
    if ([bundle isKindOfClass:NSString.class]) answer[@"bundleID"] = bundle;
  }
  return answer;
}

/// `press` or `longPress` on the cursor's element: an accessibility action, never a touch. The
/// call returns once the app has handled it (up to ~3 s when the screen navigates).
static NSDictionary *performOnCursor(NSString *selectorName) {
  id element = cursorElement();
  if (!element) return failure(@"the VoiceOver cursor is on no element");
  SEL selector = NSSelectorFromString(selectorName);
  if (![element respondsToSelector:selector]) return failure(@"the element cannot perform it");
  NSMethodSignature *signature = [element methodSignatureForSelector:selector];
  BOOL performed = YES;
  if (signature.methodReturnType[0] == 'B' || signature.methodReturnType[0] == 'c') {
    performed = ((BOOL (*)(id, SEL))objc_msgSend)(element, selector);
  } else {
    ((void (*)(id, SEL))objc_msgSend)(element, selector);
  }
  return @{@"ok" : @YES, @"performed" : @(performed)};
}

// MARK: - VoiceOver restart watch

/// Marks the helper stale once VoiceOver goes off after it talked to the server.
static void watchTick(void) {
  int (*getter)(void) = voiceOverGetter();
  if (!getter) return;
  int enabled = getter() != 0;
  if (lastEnabled == 1 && enabled == 0 && serverTouched) stale = YES;
  lastEnabled = enabled;
}

static void startRestartWatch(void) {
  [NSThread detachNewThreadWithBlock:^{
    while (!stale) {
      @autoreleasepool {
        @try {
          watchTick();
        } @catch (NSException *exception) {
          fprintf(stderr, "restart watch tick failed: %s\n", exception.reason.UTF8String ?: "unknown");
        }
      }
      [NSThread sleepForTimeInterval:0.05];
    }
  }];
}

static NSDictionary *answerOp(NSDictionary *request) {
  NSString *op = [request[@"op"] isKindOfClass:NSString.class] ? request[@"op"] : @"";
  BOOL settingOnly = [op isEqualToString:@"status"] || [op isEqualToString:@"enabled"]
      || [op isEqualToString:@"restoreAppAccess"]
      || [op isEqualToString:@"enable"] || [op isEqualToString:@"disable"]
      || [op isEqualToString:@"speechRate"] || [op isEqualToString:@"setSpeechRate"]
      || [op isEqualToString:@"captionPanel"] || [op isEqualToString:@"setCaptionPanel"];
  if (stale && !settingOnly) return failure(@"stale: VoiceOver restarted after this helper connected");
  @try {
    if ([op isEqualToString:@"status"]) return status(YES);
    if ([op isEqualToString:@"enabled"]) {
      deliverPendingNotifications();
      return status(NO);
    }
    if ([op isEqualToString:@"enable"]) return setEnabled(YES);
    if ([op isEqualToString:@"disable"]) return setEnabled(NO);
    if ([op isEqualToString:@"restoreAppAccess"]) return restoreAppAccess();
    if ([op isEqualToString:@"speechRate"]) return speechRate();
    if ([op isEqualToString:@"setSpeechRate"]) return setSpeechRate(request[@"rate"]);
    if ([op isEqualToString:@"captionPanel"]) return captionPanel();
    if ([op isEqualToString:@"setCaptionPanel"]) return setCaptionPanel(request[@"shown"]);
    if ([op isEqualToString:@"commands"]) {
      return supportedCommands([request[@"names"] isKindOfClass:NSArray.class] ? request[@"names"] : @[]);
    }
    if ([op isEqualToString:@"command"]) return triggerCommand(request[@"name"]);
    if ([op isEqualToString:@"cursor"]) return cursor();
    if ([op isEqualToString:@"press"]) return performOnCursor(@"press");
    if ([op isEqualToString:@"longPress"]) return performOnCursor(@"longPress");
  } @catch (NSException *exception) {
    return failure(exception.reason ?: exception.name);
  }
  return failure([NSString stringWithFormat:@"unknown op: %@", op]);
}

/// Every answer names this process, so the daemon knows which helper answered.
static NSDictionary *answer(NSDictionary *request) {
  NSMutableDictionary *result = [answerOp(request) mutableCopy];
  result[@"instance"] = @(getpid());
  if (stale) result[@"stale"] = @YES;
  return result;
}

/// One helper per Simulator and owner: a copy an earlier daemon of the same owner left behind is
/// ended first. The pid file lives in this Simulator's own temporary directory.
static void replaceEarlierInstance(NSString *owner) {
  // Per owner (the daemon's data directory): daemons of other builds keep their own helper.
  NSString *name = [NSString stringWithFormat:@"trail-sim-screen-reader-%@.pid", owner];
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
  NSString *previous = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
  pid_t pid = (pid_t)previous.intValue;
  if (pid > 0 && pid != getpid()) {
    char name[4096] = {0};
    if (proc_pidpath(pid, name, sizeof(name)) > 0 &&
        [[NSString stringWithUTF8String:name].lastPathComponent isEqualToString:kHelperName]) {
      kill(pid, SIGKILL);
    }
  }
  [[NSString stringWithFormat:@"%d", getpid()] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

int main(int argc, char *argv[]) {
  @autoreleasepool {
    signal(SIGPIPE, SIG_IGN);
    outputLock = [NSObject new];
    NSCharacterSet *unsafe = [NSCharacterSet alphanumericCharacterSet].invertedSet;
    NSString *owner = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"default";
    owner = [[owner componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@""];
    replaceEarlierInstance(owner.length > 0 ? owner : @"default");
    accessibilityLibrary();
    startRestartWatch();
    emit(@{@"ok" : @YES, @"ready" : @YES});
    char *line = NULL;
    size_t capacity = 0;
    while (getline(&line, &capacity, stdin) > 0) {
      @autoreleasepool {
        NSData *data = [NSData dataWithBytes:line length:strlen(line)];
        id request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        emit([request isKindOfClass:NSDictionary.class] ? answer(request) : failure(@"the request is not a JSON object"));
      }
    }
    free(line);
  }
  return 0;
}
