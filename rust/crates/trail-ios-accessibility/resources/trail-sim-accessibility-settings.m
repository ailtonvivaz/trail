#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int (*GetBoolFn)(void);
typedef void (*SetBoolFn)(int);
typedef long (*GetLongFn)(long);
typedef void (*SetLongFn)(long, long);
typedef int (*GetCategoryEnabledFn)(long);
typedef void (*SetCategoryEnabledFn)(long, int);

typedef struct {
  const char *key;
  const char *getter;
  const char *setter;
} BoolSetting;

static const BoolSetting kBoolSettings[] = {
    {"bold-text", "_AXSEnhanceTextLegibilityEnabled", "_AXSSetEnhanceTextLegibilityEnabled"},
    {"reduce-motion", "_AXSReduceMotionEnabled", "_AXSSetReduceMotionEnabled"},
    {"reduce-transparency", "_AXSEnhanceBackgroundContrastEnabled",
     "_AXSSetEnhanceBackgroundContrastEnabled"},
    {"button-shapes", "_AXSButtonShapesEnabled", "_AXSSetButtonShapesEnabled"},
    /* Smart Invert (Settings > Accessibility > Display & Text Size). */
    {"invert-colors", "_AXSInvertColorsEnabled", "_AXSInvertColorsSetEnabled"},
};

static void *axHandle(void) {
  static void *handle;
  if (!handle) handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW);
  return handle;
}

static void *mediaHandle(void) {
  static void *handle;
  if (!handle) {
    handle = dlopen(
        "/System/Library/Frameworks/MediaAccessibility.framework/MediaAccessibility",
        RTLD_NOW);
  }
  return handle;
}

static void *optionalSymbol(void *handle, const char *name) {
  return handle ? dlsym(handle, name) : NULL;
}

static const BoolSetting *findBool(const char *key) {
  size_t count = sizeof(kBoolSettings) / sizeof(kBoolSettings[0]);
  for (size_t index = 0; index < count; index++) {
    if (strcmp(kBoolSettings[index].key, key) == 0) return &kBoolSettings[index];
  }
  return NULL;
}

static int readBool(const BoolSetting *setting, int *value) {
  GetBoolFn getter = (GetBoolFn)optionalSymbol(axHandle(), setting->getter);
  if (!getter) return 0;
  *value = getter() ? 1 : 0;
  return 1;
}

static int writeBool(const BoolSetting *setting, int enabled) {
  SetBoolFn setter = (SetBoolFn)optionalSymbol(axHandle(), setting->setter);
  if (!setter) return 0;
  setter(enabled);
  return 1;
}

static int readColorFilter(const char **name) {
  GetLongFn getType = (GetLongFn)optionalSymbol(mediaHandle(), "MADisplayFilterPrefGetType");
  GetCategoryEnabledFn getter = (GetCategoryEnabledFn)optionalSymbol(
      mediaHandle(), "MADisplayFilterPrefGetCategoryEnabled");
  if (!getType || !getter) return 0;
  if (!getter(1)) {
    *name = "none";
    return 1;
  }
  switch (getType(1)) {
    case 1: *name = "grayscale"; break;
    case 2: *name = "protanopia"; break;
    case 4: *name = "deuteranopia"; break;
    case 8: *name = "tritanopia"; break;
    default: *name = "none"; break;
  }
  return 1;
}

static long colorFilterValue(const char *name) {
  if (strcmp(name, "grayscale") == 0) return 1;
  if (strcmp(name, "protanopia") == 0) return 2;
  if (strcmp(name, "deuteranopia") == 0) return 4;
  if (strcmp(name, "tritanopia") == 0) return 8;
  return 0;
}

static int setColorFilter(const char *name) {
  long value = colorFilterValue(name);
  if (value == 0 && strcmp(name, "none") != 0) return 0;
  SetLongFn setType = (SetLongFn)optionalSymbol(mediaHandle(), "MADisplayFilterPrefSetType");
  SetCategoryEnabledFn setEnabled = (SetCategoryEnabledFn)optionalSymbol(
      mediaHandle(), "MADisplayFilterPrefSetCategoryEnabled");
  SetBoolFn setGrayscale = (SetBoolFn)optionalSymbol(axHandle(), "_AXSGrayscaleSetEnabled");
  if (!setType || !setEnabled || !setGrayscale) return 0;
  if (value == 0) {
    setEnabled(1, 0);
  } else {
    setType(1, value);
    setEnabled(1, 1);
  }
  setGrayscale(value == 1);
  return 1;
}

static int parseToggle(const char *value) {
  if (strcmp(value, "on") == 0) return 1;
  if (strcmp(value, "off") == 0) return 0;
  return -1;
}

static void printStatus(void) {
  printf("{");
  size_t count = sizeof(kBoolSettings) / sizeof(kBoolSettings[0]);
  for (size_t index = 0; index < count; index++) {
    int value = 0;
    if (readBool(&kBoolSettings[index], &value)) {
      printf("\"%s\":{\"supported\":true,\"value\":\"%s\"},",
             kBoolSettings[index].key, value ? "on" : "off");
    } else {
      printf("\"%s\":{\"supported\":false,\"reason\":\"private symbol unavailable\"},",
             kBoolSettings[index].key);
    }
  }
  const char *colorFilter = NULL;
  if (readColorFilter(&colorFilter)) {
    printf("\"color-filter\":{\"supported\":true,\"value\":\"%s\"}}\n", colorFilter);
  } else {
    printf("\"color-filter\":{\"supported\":false,\"reason\":\"private symbol unavailable\"}}\n");
  }
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "status") == 0) {
    printStatus();
    return 0;
  }
  if (argc == 4 && strcmp(argv[1], "set") == 0) {
    const BoolSetting *setting = findBool(argv[2]);
    if (setting) {
      int enabled = parseToggle(argv[3]);
      if (enabled < 0) return 64;
      return writeBool(setting, enabled) ? 0 : 69;
    }
    if (strcmp(argv[2], "color-filter") == 0 && setColorFilter(argv[3])) return 0;
    return 64;
  }
  fprintf(stderr, "usage: status | set <key> <value>\n");
  return 64;
}
