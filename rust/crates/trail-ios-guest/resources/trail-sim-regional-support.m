// trail-sim-regional-support: the languages, regions and time zones a Simulator's own runtime offers.
//
// Runs inside the guest (`simctl spawn`), because the lists are the runtime's: its Foundation, its ICU data and its
// zone database, not the Mac's. Prints one JSON object:
//   {"languages":[BCP 47]|null,"regions":[ISO 3166]|null,"timeZones":[IANA]|null}
// `languages` is what Settings > General > Language & Region offers as the device language (`+[NSLocale
// systemLanguages]`, private; null on a runtime without it).

#import <Foundation/Foundation.h>

static id listOrNull(NSArray *list) {
  return list.count > 0 ? list : (id)[NSNull null];
}

int main(void) {
  @autoreleasepool {
    NSArray *languages = nil;
    SEL systemLanguages = NSSelectorFromString(@"systemLanguages");
    if ([NSLocale respondsToSelector:systemLanguages]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
      id answer = [NSLocale performSelector:systemLanguages];
#pragma clang diagnostic pop
      if ([answer isKindOfClass:[NSArray class]]) languages = answer;
    }
    NSDictionary *lists = @{
      @"languages" : listOrNull(languages),
      @"regions" : listOrNull([NSLocale ISOCountryCodes]),
      @"timeZones" : listOrNull([NSTimeZone knownTimeZoneNames]),
    };
    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:lists options:0 error:&error];
    if (json == nil) {
      fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
      return 1;
    }
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
  }
  return 0;
}
