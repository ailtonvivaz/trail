// Reads and changes one application's notification authorization inside a booted iOS Simulator,
// through the same BulletinBoard settings connection the Settings app uses.
//
// SpringBoard's BBServer owns the state: it reads VersionedSectionInfo.plist at boot and keeps it
// in memory, so writing the file changes nothing until the next boot. A change made here is live
// at once (Settings and the app see it), and SpringBoard persists it itself.
//
// BBServer refuses a settings connection without `com.apple.bulletinboard.settings`; in a
// Simulator the entitlements of a guest process come from its `__TEXT,__entitlements` section,
// which the host build adds.
//
// Usage:
//   trail-sim-notification-settings status <bundle-id>
//   trail-sim-notification-settings set <bundle-id> <0|1|2> <display-name>
// Output: one JSON object, {"present":false} or {"present":true,"authorizationStatus":N}.
// Exit 0 on success; 2 for bad arguments; 3 when the API is missing; 4 when BBServer does not
// answer (a refused connection never calls back).

#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <dlfcn.h>

static const NSTimeInterval kAnswerTimeout = 5.0;

static void fail(int code, NSString *message) {
  fprintf(stderr, "%s\n", message.UTF8String);
  exit(code);
}

static void requireSelector(id target, NSString *name) {
  if (![target respondsToSelector:NSSelectorFromString(name)]) {
    fail(3, [NSString stringWithFormat:@"BulletinBoard has no %@ on this runtime.", name]);
  }
}

/// Runs the main run loop until `done` is set: BBSettingsGateway answers on the main queue.
static void waitFor(BOOL *done, NSString *what) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kAnswerTimeout];
  while (!*done && [deadline timeIntervalSinceNow] > 0) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
  }
  if (!*done) {
    fail(4, [NSString stringWithFormat:@"BulletinBoard did not answer %@ within %.0f s.", what,
                                       kAnswerTimeout]);
  }
}

static id readSection(id gateway, NSString *bundleID) {
  requireSelector(gateway, @"getSectionInfoForSectionID:withCompletion:");
  __block BOOL done = NO;
  __block id section = nil;
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      gateway, NSSelectorFromString(@"getSectionInfoForSectionID:withCompletion:"), bundleID,
      ^(id info) {
        section = info;
        done = YES;
      });
  waitFor(&done, @"the read");
  return section;
}

static void printSection(id section) {
  if (!section) {
    printf("{\"present\":false}\n");
    return;
  }
  NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(
      section, NSSelectorFromString(@"authorizationStatus"));
  printf("{\"present\":true,\"authorizationStatus\":%ld}\n", (long)status);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 3) fail(2, @"usage: status <bundle-id> | set <bundle-id> <0|1|2> <display-name>");
    if (!dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard",
                RTLD_NOW)) {
      fail(3, @"BulletinBoard.framework could not be loaded.");
    }
    Class gatewayClass = NSClassFromString(@"BBSettingsGateway");
    Class sectionClass = NSClassFromString(@"BBSectionInfo");
    if (!gatewayClass || !sectionClass) fail(3, @"BulletinBoard settings classes are missing.");

    NSString *command = @(argv[1]);
    NSString *bundleID = @(argv[2]);
    id gateway = [[gatewayClass alloc] init];

    if ([command isEqualToString:@"status"]) {
      printSection(readSection(gateway, bundleID));
      return 0;
    }
    if (![command isEqualToString:@"set"] || argc < 5) fail(2, @"set needs <0|1|2> <display-name>.");

    NSInteger status = atol(argv[3]);
    if (status < 0 || status > 2) fail(2, @"status must be 0 (not determined), 1 or 2.");
    id section = readSection(gateway, bundleID);
    if (!section) {
      if (status == 0) {  // Nothing recorded is already "not determined".
        printSection(nil);
        return 0;
      }
      requireSelector(sectionClass, @"defaultSectionInfoForType:");
      section = ((id (*)(id, SEL, NSInteger))objc_msgSend)(
          sectionClass, NSSelectorFromString(@"defaultSectionInfoForType:"), 0);
      ((void (*)(id, SEL, id))objc_msgSend)(section, NSSelectorFromString(@"setSectionID:"),
                                            bundleID);
      ((void (*)(id, SEL, id))objc_msgSend)(section, NSSelectorFromString(@"setDisplayName:"),
                                            @(argv[4]));
    }
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(
        section, NSSelectorFromString(@"setAuthorizationStatus:"), status);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(section, NSSelectorFromString(@"setAllowsNotifications:"),
                                            status == 2);

    requireSelector(gateway, @"setSectionInfo:forSectionID:withCompletion:");
    __block BOOL done = NO;
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(
        gateway, NSSelectorFromString(@"setSectionInfo:forSectionID:withCompletion:"), section,
        bundleID, ^{
          done = YES;
        });
    waitFor(&done, @"the change");
    printSection(readSection([[gatewayClass alloc] init], bundleID));
  }
  return 0;
}
