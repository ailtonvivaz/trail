// Synthetic camera on the iOS Simulator — guest part of the dylib.
//
// The Simulator has no camera: `AVCaptureDevice.default(for:.video)` returns nil and the app concludes
// there is no hardware (`expo-camera`, for example, has a branch
// `#if targetEnvironment(simulator) && AVCaptureDevice.default(for:.video) == nil` that returns
// a GENERATED photo). The strategy here is not to make AVFoundation work, but to replace
// what the app sees — device, input, session and preview become our own shells fed by the frame the
// daemon wrote (see TrailCameraFrame.h).
//
// The fake classes are SUBCLASSES of the real classes (device/input/photo/connection), instantiated
// without init and with every inherited selector we do not implement diverted to the forwarding net — see the
// "Fake subclass hardening" block. Duck typing over NSObject does not work: it only passes in ObjC,
// and Swift aborts the process when bridging the array to `[AVCaptureDevice]`.
//
// Coverage: device discovery, `AVCaptureSession` (accept input/output, run)
// and `AVCaptureVideoPreviewLayer` (the app SEES the image), photo, frames and metadata, each with its own
// criterion — real coverage is reported by `describe()` in the core,
// never promised in the client.

#import "TrailCameraHook.h"
#import "TrailCameraFrame.h"
#import "TrailHooksGate.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreImage/CoreImage.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <mach/mach_time.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>

// ---------------------------------------------------------------------------
// Diagnostic log (opt-in via `TRAIL_HOOKS_DEBUG=1` in the simulator environment).
//
// It exists because debugging injection blind costs a build+relaunch round per hypothesis: the hooks
// run INSIDE the user's app, with no stdout of ours. When off, it costs one cached getenv.
// `xcrun simctl spawn <udid> log stream --predicate 'subsystem == "com.trail.hooks"'`.
// ---------------------------------------------------------------------------

static BOOL trail_hooks_debug(void) {
  static BOOL enabled = NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const char *value = getenv("TRAIL_HOOKS_DEBUG");
    enabled = value && value[0] && value[0] != '0';
  });
  return enabled;
}

static os_log_t trail_hooks_log(void) {
  static os_log_t log = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ log = os_log_create("com.trail.hooks", "camera"); });
  return log;
}

#define TRAIL_CAM_LOG(fmt, ...)                                                                    \
  do {                                                                                             \
    if (trail_hooks_debug()) os_log(trail_hooks_log(), fmt, ##__VA_ARGS__);                         \
  } while (0)

// ---------------------------------------------------------------------------
// Config (same pattern as the network: JSON in a file, reread by mtime with throttling).
// ---------------------------------------------------------------------------

static NSString *gConfigPath = nil;
static NSString *gFramePath = nil;
static NSString *gCaptureStatePath = nil;
static BOOL gEnabled = NO;
static BOOL gCameraHooksInstalled = NO;
static NSTimeInterval gLastStat = 0;
static long gLastMtime = -1;
static NSInteger gActiveCaptureSessions = 0;
static BOOL gHasCapturedOnce = NO;

static id trail_capture_state_lock(void) {
  static NSObject *lock = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
  return lock;
}

static void trail_camera_set_capture_state_path(id candidate) {
  if (![candidate isKindOfClass:[NSString class]]) return;
  NSString *path = (NSString *)candidate;
  if (path.length == 0) return;
  @synchronized(trail_capture_state_lock()) {
    if (![path isEqualToString:gCaptureStatePath]) {
      gCaptureStatePath = [path copy];
    }
  }
}

static void trail_camera_write_capture_state(NSInteger activeSessions, BOOL hasCaptured) {
  NSString *captureStatePath = nil;
  @synchronized(trail_capture_state_lock()) {
    captureStatePath = gCaptureStatePath;
  }
  if (captureStatePath.length == 0) return;
  @autoreleasepool {
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    if (![bundleId isKindOfClass:[NSString class]] || bundleId.length == 0) return;
    NSDictionary *payload = @{
      @"bundleId": bundleId,
      @"pid": @([[NSProcessInfo processInfo] processIdentifier]),
      @"activeSessions": @(activeSessions),
      @"hasCaptured": @(hasCaptured),
    };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&error];
    if (!data || ![data writeToFile:captureStatePath options:NSDataWritingAtomic error:&error]) {
      TRAIL_CAM_LOG("camera capture state write failed: %{public}s",
                    error.localizedDescription.UTF8String ?: "unknown error");
    }
  }
}

@interface TrailCaptureSessionTracker : NSObject
@property(nonatomic, assign) BOOL running;
- (void)markRunning:(BOOL)running;
@end

@implementation TrailCaptureSessionTracker

- (void)markRunning:(BOOL)running {
  NSInteger count = 0;
  BOOL hasCaptured = NO;
  BOOL changed = NO;
  @synchronized(trail_capture_state_lock()) {
    if (self.running == running) return;
    self.running = running;
    changed = YES;
    if (running) {
      gActiveCaptureSessions += 1;
      gHasCapturedOnce = YES;
    } else if (gActiveCaptureSessions > 0) {
      gActiveCaptureSessions -= 1;
    }
    count = gActiveCaptureSessions;
    hasCaptured = gHasCapturedOnce;
  }
  if (changed) {
    trail_camera_write_capture_state(count, hasCaptured);
  }
}

- (void)dealloc {
  [self markRunning:NO];
}

@end

static const void *kTrailCaptureTrackerKey = &kTrailCaptureTrackerKey;

static TrailCaptureSessionTracker *trail_capture_tracker(id session, BOOL createIfMissing) {
  @synchronized(trail_capture_state_lock()) {
    TrailCaptureSessionTracker *tracker = objc_getAssociatedObject(session, kTrailCaptureTrackerKey);
    if (!tracker && createIfMissing) {
      tracker = [[TrailCaptureSessionTracker alloc] init];
      objc_setAssociatedObject(session, kTrailCaptureTrackerKey, tracker, OBJC_ASSOCIATION_RETAIN);
    }
    return tracker;
  }
}

void trail_camera_write_handshake_once(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    if (!gCameraHooksInstalled || !trail_gate_active()) return;
    @autoreleasepool {
      const char *rawConfigPath = getenv("TRAIL_CAMERA_CONFIG");
      if (!rawConfigPath || !rawConfigPath[0]) return;
      NSString *configPath = [NSString stringWithUTF8String:rawConfigPath];
      NSError *error = nil;
      NSData *data = [NSData dataWithContentsOfFile:configPath options:0 error:&error];
      NSDictionary *config =
          data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
      NSString *handshakePath =
          [config isKindOfClass:[NSDictionary class]] ? config[@"handshakePath"] : nil;
      if ([config isKindOfClass:[NSDictionary class]]) {
        trail_camera_set_capture_state_path(config[@"captureStatePath"]);
      }
      NSString *sessionId =
          [config isKindOfClass:[NSDictionary class]] ? config[@"sessionId"] : nil;
      NSNumber *generation =
          [config isKindOfClass:[NSDictionary class]] ? config[@"generation"] : nil;
      NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
      if (![handshakePath isKindOfClass:[NSString class]] || handshakePath.length == 0 ||
          ![sessionId isKindOfClass:[NSString class]] || sessionId.length == 0 ||
          ![generation isKindOfClass:[NSNumber class]] ||
          ![bundleId isKindOfClass:[NSString class]] || bundleId.length == 0) {
        TRAIL_CAM_LOG("camera handshake skipped: invalid config or bundle");
        return;
      }
      NSDictionary *handshake = @{
        @"bundleId": bundleId,
        @"pid": @([[NSProcessInfo processInfo] processIdentifier]),
        @"sessionId": sessionId,
        @"generation": generation
      };
      NSData *handshakeData =
          [NSJSONSerialization dataWithJSONObject:handshake options:0 error:&error];
      if (!handshakeData ||
          ![handshakeData writeToFile:handshakePath options:NSDataWritingAtomic error:&error]) {
        TRAIL_CAM_LOG("camera handshake write failed: %{public}s",
                      error.localizedDescription.UTF8String ?: "unknown error");
      }
    }
  });
}

static void trail_camera_reload_config(void) {
  if (!gConfigPath) {
    // Lazy, like the network: the constructor cannot allocate an NSString (deadlock in dyld init).
    const char *cfg = getenv("TRAIL_CAMERA_CONFIG");
    if (!cfg || !cfg[0]) return;
    gConfigPath = [[NSString alloc] initWithUTF8String:cfg];
  }
  NSTimeInterval now = CFAbsoluteTimeGetCurrent();
  if (now - gLastStat < 1.0) return;
  gLastStat = now;

  NSDictionary *attrs =
      [[NSFileManager defaultManager] attributesOfItemAtPath:gConfigPath error:NULL];
  if (!attrs) {
    gEnabled = NO;
    gLastMtime = -1;
    return;
  }
  long mtime = (long)[[attrs fileModificationDate] timeIntervalSince1970];
  if (mtime == gLastMtime) return;
  gLastMtime = mtime;

  NSData *data = [NSData dataWithContentsOfFile:gConfigPath];
  NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]
                           : nil;
  if (![cfg isKindOfClass:[NSDictionary class]]) {
    gEnabled = NO;
    return;
  }
  gEnabled = [cfg[@"enabled"] boolValue];
  trail_camera_set_capture_state_path(cfg[@"captureStatePath"]);
  NSString *framePath = cfg[@"framePath"];
  if ([framePath isKindOfClass:[NSString class]] && framePath.length > 0) {
    if (![framePath isEqualToString:gFramePath]) {
      gFramePath = [framePath copy];
      trail_frame_close();
    }
  }
  if (gEnabled && gFramePath) {
    // Reopen whenever the config changes: the host may have recreated the file with another size.
    trail_frame_open([gFramePath fileSystemRepresentation]);
  }
}

static BOOL trail_camera_active(void) {
  // Gate first (lazy, cached): an app outside the allowlist does not even read the config.
  if (!trail_gate_active()) return NO;
  trail_camera_reload_config();
  return gEnabled && gFramePath != nil;
}

/**
 * CGImage of the current frame, or NULL. The caller owns it (CGImageRelease).
 *
 * The copy (`CFDataCreate`) happens INSIDE the callback, with the mapping locked: the `mmap`
 * pointer cannot outlive the call (see `trail_frame_read`).
 */
static void trail_camera_image_reader(void *context, const uint8_t *pixels, uint32_t width,
                                     uint32_t height, uint32_t bytesPerRow, uint32_t seq) {
  (void)seq;
  CGImageRef *out = (CGImageRef *)context;
  CFDataRef data = CFDataCreate(NULL, pixels, (CFIndex)(bytesPerRow * height));
  if (!data) return;
  CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
  CFRelease(data);
  if (!provider) return;

  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  // BGRA little-endian = what the host writes (equivalent to kCVPixelFormatType_32BGRA).
  *out = CGImageCreate(width, height, 8, 32, bytesPerRow, space,
                       kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL,
                       false, kCGRenderingIntentDefault);
  CGColorSpaceRelease(space);
  CGDataProviderRelease(provider);
}

/** Dimensions of the current frame (0/0 when there is no frame) — used by `formatDescription`. */
static void trail_camera_dims_reader(void *context, const uint8_t *pixels, uint32_t width,
                                    uint32_t height, uint32_t bytesPerRow, uint32_t seq) {
  (void)pixels;
  (void)bytesPerRow;
  (void)seq;
  uint32_t *out = (uint32_t *)context;
  out[0] = width;
  out[1] = height;
}

static void trail_camera_current_dims(uint32_t *width, uint32_t *height) {
  uint32_t dims[2] = {0, 0};
  trail_frame_read(trail_camera_dims_reader, dims);
  if (width) *width = dims[0];
  if (height) *height = dims[1];
}

static CGImageRef trail_camera_current_image(void) {
  CGImageRef image = NULL;
  trail_frame_read(trail_camera_image_reader, &image);
  return image;
}

// ---------------------------------------------------------------------------
// Fake device and input.
//
// Why a REAL SUBCLASS and not duck typing over NSObject: ObjC accepts any object
// that responds to the selectors, but SWIFT does not. When bridging an `NSArray` to `[AVCaptureDevice]`,
// Swift checks element by element (`_arrayForceCast`) and aborts the process:
//
//   Fatal error: NSArray element failed to match the Swift Array Element type
//   Expected AVCaptureDevice but found TrailFakeCaptureDevice
//
// Measured in the sample app (expo-camera is Swift) when reading `discoverySession.devices`. The native probe is
// ObjC, so it never hit this — the real app found it. No superclass `init` is
// called (it is NS_UNAVAILABLE and would touch Apple's internal state): we instantiate with a raw `alloc`, and
// `trail_seal_fake_subclass` diverts EVERY inherited selector we do not implement to the forwarding net,
// so Apple's IMP never runs against zeroed ivars. Same technique family
// as FauxCam (`class_createInstance` over a subclass of `AVCaptureDevice`).
// ---------------------------------------------------------------------------

/**
 * Device format. It has to exist because `activeFormat` is NON-OPTIONAL in Swift: without
 * it the hardening returned nil and the app died reading `device.activeFormat.videoMaxZoomFactor`
 * (the sample app's `Flip` took the app down inside expo-camera's `updateZoom()`).
 */
@interface TrailFakeDeviceFormat : AVCaptureDeviceFormat
@end

@implementation TrailFakeDeviceFormat

- (AVMediaType)mediaType {
  return AVMediaTypeVideo;
}
- (CGFloat)videoMaxZoomFactor {
  // A synthetic camera has no optical or digital zoom: 1x is the only honest factor.
  return 1.0;
}
- (CGFloat)videoZoomFactorUpscaleThreshold {
  return 1.0;
}
- (BOOL)isVideoBinned {
  return NO;
}
- (BOOL)isVideoHDRSupported {
  return NO;
}
- (NSArray<AVFrameRateRange *> *)videoSupportedFrameRateRanges {
  return @[];
}
/** `formatDescription` is read by whoever wants the frame DIMENSIONS; we return a real one. */
- (CMFormatDescriptionRef)formatDescription {
  static CMVideoFormatDescriptionRef description = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    uint32_t width = 0, height = 0;
    trail_camera_current_dims(&width, &height);
    CMVideoFormatDescriptionCreate(NULL, kCVPixelFormatType_32BGRA, (int32_t)(width ?: 1080),
                                   (int32_t)(height ?: 1440), NULL, &description);
  });
  return description;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

static id trail_fake_format(void) {
  static TrailFakeDeviceFormat *format = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ format = [TrailFakeDeviceFormat alloc]; });
  return format;
}

@interface TrailFakeCaptureDevice : AVCaptureDevice
@property(nonatomic, copy) NSString *trailUniqueID;
@property(nonatomic) AVCaptureDevicePosition trailPosition;
@end

@implementation TrailFakeCaptureDevice

- (NSString *)uniqueID {
  return self.trailUniqueID;
}
- (NSString *)modelID {
  return @"Trail Synthetic Camera";
}
- (NSString *)localizedName {
  return self.trailPosition == AVCaptureDevicePositionFront ? @"Trail Front Camera"
                                                            : @"Trail Back Camera";
}
- (NSString *)manufacturer {
  return @"Trail";
}
- (AVCaptureDevicePosition)position {
  return self.trailPosition;
}
- (AVCaptureDeviceType)deviceType {
  return AVCaptureDeviceTypeBuiltInWideAngleCamera;
}
- (BOOL)isVirtualDevice {
  return NO;
}
- (BOOL)hasMediaType:(AVMediaType)mediaType {
  return [mediaType isEqualToString:AVMediaTypeVideo];
}
- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)preset {
  return YES;
}
- (BOOL)isConnected {
  return YES;
}
- (BOOL)isSuspended {
  return NO;
}
- (BOOL)lockForConfiguration:(NSError **)outError {
  return YES;
}
- (void)unlockForConfiguration {
}
- (NSArray<AVCaptureDeviceFormat *> *)formats {
  return @[ trail_fake_format() ];
}
- (AVCaptureDeviceFormat *)activeFormat {
  return trail_fake_format();
}
- (CGFloat)videoZoomFactor {
  return 1.0;
}
- (CGFloat)minAvailableVideoZoomFactor {
  return 1.0;
}
- (CGFloat)maxAvailableVideoZoomFactor {
  return 1.0;
}
- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)mode {
  return NO;
}
- (BOOL)isFlashAvailable {
  return NO;
}
- (BOOL)isTorchAvailable {
  return NO;
}
- (BOOL)hasTorch {
  return NO;
}

// Forwarding net: a selector we do not implement becomes a no-op returning zero, instead of
// crashing the app with an unrecognized selector. This is what makes duck typing survivable across a new
// iOS major — the alternative is a crash in the user's app.
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

@interface TrailFakeCaptureInput : AVCaptureDeviceInput
@property(nonatomic, strong) id trailDevice;
@end

@implementation TrailFakeCaptureInput
- (AVCaptureDevice *)device {
  return self.trailDevice;
}
- (NSArray<AVCaptureInputPort *> *)ports {
  return @[];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

static id trail_fake_device(AVCaptureDevicePosition position) {
  static TrailFakeCaptureDevice *back = nil;
  static TrailFakeCaptureDevice *front = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    // Raw `alloc`, no `init`: AVCaptureDevice's init is NS_UNAVAILABLE and would touch Apple's internal
    // state. Everything the app reads comes from our overrides.
    back = [TrailFakeCaptureDevice alloc];
    back.trailUniqueID = @"trail-synthetic-camera-back";
    back.trailPosition = AVCaptureDevicePositionBack;
    front = [TrailFakeCaptureDevice alloc];
    front.trailUniqueID = @"trail-synthetic-camera-front";
    front.trailPosition = AVCaptureDevicePositionFront;
  });
  return position == AVCaptureDevicePositionFront ? front : back;
}

// ---------------------------------------------------------------------------
// Photo and frames.
//
// Both deliver to the app's DELEGATE — that is what separates "the app shows it" from "the app understands it".
// The preview only paints pixels; whoever reads a QR, does liveness or saves a photo goes through here.
// ---------------------------------------------------------------------------

/**
 * `AVCapturePhoto` has no public init, so we hand over a duck-typed object with the methods
 * apps actually call (`fileDataRepresentation`, `CGImageRepresentation`). Same
 * technique as FauxCam. The forwarding net covers selectors we do not implement.
 */
@interface TrailFakeResolvedPhotoSettings : AVCaptureResolvedPhotoSettings
@property(nonatomic) int64_t trailUniqueID;
@property(nonatomic) CMVideoDimensions trailPhotoDimensions;
@end

@implementation TrailFakeResolvedPhotoSettings
- (int64_t)uniqueID {
  return _trailUniqueID;
}
- (CMVideoDimensions)photoDimensions {
  return _trailPhotoDimensions;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

@interface TrailFakePhoto : AVCapturePhoto
@property(nonatomic) CGImageRef trailImage;
@property(nonatomic, strong) AVCaptureResolvedPhotoSettings *trailResolvedSettings;
@end

@implementation TrailFakePhoto

// No `-dealloc` on purpose: a subclass of an Apple class MUST NOT have its own dealloc (the
// implicit one would call [super dealloc] and Apple's chain takes the process down — see
// `trail_fake_dealloc`). Ownership of the CGImage goes in an associated object, which
// `object_dispose` releases together with the object.
- (void)setTrailImage:(CGImageRef)image {
  _trailImage = image;
  objc_setAssociatedObject(self, "trailPhotoImage", (__bridge id)image, OBJC_ASSOCIATION_RETAIN);
}

- (NSData *)fileDataRepresentation {
  if (!_trailImage) return nil;
  // JPEG: it is what the app expects from `AVCapturePhoto` and what it saves/displays.
  NSMutableData *data = [NSMutableData data];
  CGImageDestinationRef dest = CGImageDestinationCreateWithData(
      (__bridge CFMutableDataRef)data, (__bridge CFStringRef) @"public.jpeg", 1, NULL);
  if (!dest) return nil;
  CGImageDestinationAddImage(dest, _trailImage, NULL);
  bool ok = CGImageDestinationFinalize(dest);
  CFRelease(dest);
  return ok ? data : nil;
}

- (CGImageRef)CGImageRepresentation {
  return _trailImage;
}

- (CGImageRef)previewCGImageRepresentation {
  return _trailImage;
}

- (AVCaptureResolvedPhotoSettings *)resolvedSettings {
  return _trailResolvedSettings;
}

- (NSDictionary<NSString *, id> *)metadata {
  return @{};
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

/** `AVCaptureConnection` we pass to the delegates: some apps read properties from it. */
@interface TrailFakeConnection : AVCaptureConnection
@end

@implementation TrailFakeConnection
- (BOOL)isEnabled {
  return YES;
}
- (BOOL)isActive {
  return YES;
}
- (AVCaptureVideoOrientation)videoOrientation {
  return AVCaptureVideoOrientationPortrait;
}
- (BOOL)isVideoMirrored {
  return NO;
}
- (NSArray<AVCaptureInputPort *> *)inputPorts {
  return @[];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature *signature = [super methodSignatureForSelector:selector];
  return signature ?: [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
  NSUInteger size = 0;
  NSGetSizeAndAlignment(invocation.methodSignature.methodReturnType, &size, NULL);
  if (size > 0) {
    void *zero = calloc(1, size);
    if (zero) {
      [invocation setReturnValue:zero];
      free(zero);
    }
  }
}
@end

static id trail_fake_connection(void) {
  static TrailFakeConnection *connection = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ connection = [TrailFakeConnection alloc]; });
  return connection;
}

/**
 * BGRA CMSampleBuffer from the current frame. NULL when there is no frame.
 *
 * The copy runs inside the callback (mapping locked). This is where the lock-free version died:
 * `SIGSEGV` in `_platform_memmove` when another pump remapped the file in the middle of this memcpy.
 */
static void trail_camera_sample_reader(void *context, const uint8_t *pixels, uint32_t width,
                                      uint32_t height, uint32_t bytesPerRow, uint32_t seq) {
  (void)seq;
  CVPixelBufferRef *out = (CVPixelBufferRef *)context;
  CVPixelBufferRef pixelBuffer = NULL;
  // Per-frame copy: the mapping is read-only and shared with the host, and a consumer that
  // holds the buffer must not see the bytes change under it.
  NSDictionary *attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
  if (CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_32BGRA,
                          (__bridge CFDictionaryRef)attrs, &pixelBuffer) != kCVReturnSuccess) {
    return;
  }
  CVPixelBufferLockBaseAddress(pixelBuffer, 0);
  uint8_t *dst = CVPixelBufferGetBaseAddress(pixelBuffer);
  size_t dstStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
  for (uint32_t row = 0; row < height; row++) {
    memcpy(dst + row * dstStride, pixels + (size_t)row * bytesPerRow, bytesPerRow);
  }
  CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
  *out = pixelBuffer;
}

static CMSampleBufferRef trail_camera_sample_buffer(void) {
  CVPixelBufferRef pixelBuffer = NULL;
  trail_frame_read(trail_camera_sample_reader, &pixelBuffer);
  if (!pixelBuffer) return NULL;

  CMVideoFormatDescriptionRef format = NULL;
  if (CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixelBuffer, &format) != noErr) {
    CVPixelBufferRelease(pixelBuffer);
    return NULL;
  }

  CMSampleTimingInfo timing = {
      .duration = CMTimeMake(1, 30),
      .presentationTimeStamp = CMClockMakeHostTimeFromSystemUnits(mach_absolute_time()),
      .decodeTimeStamp = kCMTimeInvalid};

  CMSampleBufferRef sample = NULL;
  OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(NULL, pixelBuffer, format, &timing,
                                                            &sample);
  CFRelease(format);
  CVPixelBufferRelease(pixelBuffer);
  return status == noErr ? sample : NULL;
}

/** `seq` of the current frame (0 = no frame). Lets the pumps skip work on a static source. */
static uint32_t trail_camera_current_seq(void) {
  return trail_frame_seq();
}

// Frame pump: one timer per registered output. 20fps is enough for what the capability
// promises (QR scanner, liveness) and the cost per frame is one buffer copy. The first version
// ran at 10fps because the only source was a STATIC image; with live video and webcam that was
// visibly choppy.
static NSMutableArray *gVideoPumps = nil;
static const double TRAIL_PUMP_INTERVAL_S = 1.0 / 20.0;
/**
 * Preview at the SAME pace as the frames (20fps). It was 30fps while the frame was 3.7 MB (720p); with the
 * canonical 4:3 frame of 1440×1080 it is 6.2 MB per copy, and 30fps of that is 186 MB/s of memcpy inside
 * the app's process — the kind of cost that already hung the main thread. 20fps is not
 * perceptible as "less fluid" in a preview and copies nothing when `seq` does not change.
 */
static const double TRAIL_PREVIEW_PUMP_INTERVAL_S = 1.0 / 20.0;

@interface TrailVideoPump : NSObject
@property(nonatomic, weak) id output;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) dispatch_source_t timer;
@end

@implementation TrailVideoPump

- (void)start {
  if (self.timer) return;
  dispatch_queue_t queue = self.queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
  self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW,
                           (uint64_t)(TRAIL_PUMP_INTERVAL_S * NSEC_PER_SEC),
                           (uint64_t)(0.02 * NSEC_PER_SEC));
  __weak TrailVideoPump *weakSelf = self;
  dispatch_source_set_event_handler(self.timer, ^{
    TrailVideoPump *pump = weakSelf;
    if (!pump) return;
    id delegate = pump.delegate;
    id output = pump.output;
    if (!delegate || !output) return;
    if (!trail_camera_active()) return;
    if (![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
      return;
    }
    CMSampleBufferRef sample = trail_camera_sample_buffer();
    if (!sample) return;
    [delegate captureOutput:output
        didOutputSampleBuffer:sample
               fromConnection:trail_fake_connection()];
    CFRelease(sample);
  });
  dispatch_resume(self.timer);
}

- (void)dealloc {
  if (_timer) dispatch_source_cancel(_timer);
}
@end


// ---------------------------------------------------------------------------
// Native iOS metadata / QR.
//
// `AVCaptureMetadataOutput` is iOS's OWN code reader — it is the default path of several
// libs (including `expo-camera`, which registers a metadata output and a video output together). Covering it is
// what makes QR work in an app that does NOT decode on its own.
//
// `AVMetadataMachineReadableCodeObject` has no public init. Duck typing does NOT work here: apps
// filter by `isKindOfClass:` before reading `stringValue`. Solution: create at runtime a
// SUBCLASS of the real class (`objc_allocateClassPair`) and override the getters — this way
// `isKindOfClass:` passes and no superclass ivar needs to be initialized, because everything
// the app reads comes from our overrides. Same technique family as FauxCam.
// ---------------------------------------------------------------------------

static Class gTrailMetadataClass = NULL;
static const char *kTrailMetaString = "trailMetaString";
static const char *kTrailMetaType = "trailMetaType";

static NSString *trail_meta_string(id self, SEL _cmd) {
  return objc_getAssociatedObject(self, kTrailMetaString);
}
static NSString *trail_meta_type(id self, SEL _cmd) {
  return objc_getAssociatedObject(self, kTrailMetaType);
}
static const char *kTrailMetaBounds = "trailMetaBounds";

static CGRect trail_meta_bounds(id self, SEL _cmd) {
  // Normalized bounds: the app uses them to draw the frame over the preview. A centered
  // rectangle is honest — the code fills the whole frame we inject. When the app asks for the version
  // TRANSFORMED into preview space, we store the already converted rectangle in the object itself.
  // NSValue by bytes, not `CGRectValue`: that one comes from UIKit, and this file does not import UIKit.
  NSValue *stored = objc_getAssociatedObject(self, kTrailMetaBounds);
  if (stored && strcmp(stored.objCType, @encode(CGRect)) == 0) {
    CGRect bounds = CGRectZero;
    [stored getValue:&bounds];
    return bounds;
  }
  return CGRectMake(0.25, 0.25, 0.5, 0.5);
}
static NSArray *trail_meta_corners(id self, SEL _cmd) {
  return @[];
}
static CMTime trail_meta_time(id self, SEL _cmd) {
  return CMClockMakeHostTimeFromSystemUnits(mach_absolute_time());
}
static CMTime trail_meta_duration(id self, SEL _cmd) {
  return CMTimeMake(1, 30);
}

static void trail_metadata_class_init(void) {
  if (gTrailMetadataClass) return;
  Class real = objc_getClass("AVMetadataMachineReadableCodeObject");
  if (!real) return;
  Class subclass = objc_allocateClassPair(real, "TrailMetadataCodeObject", 0);
  if (!subclass) {
    gTrailMetadataClass = objc_getClass("TrailMetadataCodeObject");
    return;
  }
  class_addMethod(subclass, @selector(stringValue), (IMP)trail_meta_string, "@@:");
  class_addMethod(subclass, @selector(type), (IMP)trail_meta_type, "@@:");
  class_addMethod(subclass, @selector(bounds), (IMP)trail_meta_bounds, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
  class_addMethod(subclass, @selector(corners), (IMP)trail_meta_corners, "@@:");
  class_addMethod(subclass, @selector(time), (IMP)trail_meta_time, "{?=qiIq}@:");
  class_addMethod(subclass, @selector(duration), (IMP)trail_meta_duration, "{?=qiIq}@:");
  objc_registerClassPair(subclass);
  gTrailMetadataClass = subclass;
}

/** Same code/type, bounds in the requested space — used by `transformedMetadataObject...`. */
static id trail_metadata_object_with_bounds(id source, CGRect bounds) {
  if (!gTrailMetadataClass) return source;
  id object = [gTrailMetadataClass alloc]; // no init: everything comes from the overrides
  objc_setAssociatedObject(object, kTrailMetaString,
                           objc_getAssociatedObject(source, kTrailMetaString),
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(object, kTrailMetaType,
                           objc_getAssociatedObject(source, kTrailMetaType),
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(object, kTrailMetaBounds,
                           [NSValue valueWithBytes:&bounds objCType:@encode(CGRect)],
                           OBJC_ASSOCIATION_RETAIN);
  return object;
}

/**
 * Detects codes in the injected frame and returns objects the app accepts. Trail does NOT implement
 * a decoder — it uses the system's on the frame it injected itself (an idea from FauxCam).
 *
 * Warning: the detector is **CIDetector (CoreImage)**, not Vision. FauxCam uses Vision, but inside the app
 * in the Simulator Vision fails: `com.apple.Vision Code=9 "Could not create inference context"`
 * (measured, on every call). `CIDetector` works in the same process. Cost of this choice:
 * CIDetector only reads **QR** — 1D (EAN/Code128) and PDF417 are left out and are reported as not
 * covered, instead of silently not working.
 */
static NSArray *trail_metadata_objects_for_frame(void) {
  trail_metadata_class_init();
  if (!gTrailMetadataClass) return @[];

  // Image already COPIED from the mapping (the CGImage owns the bytes): detection is slow and must not
  // run holding the frame lock — nor over a pointer another remap may invalidate.
  CGImageRef image = trail_camera_current_image();
  if (!image) return @[];

  CIImage *ciImage = [CIImage imageWithCGImage:image];
  CGImageRelease(image);
  CIDetector *detector = [CIDetector detectorOfType:CIDetectorTypeQRCode
                                            context:nil
                                            options:@{CIDetectorAccuracy: CIDetectorAccuracyHigh}];
  NSArray *features = [detector featuresInImage:ciImage];

  NSMutableArray *objects = [NSMutableArray array];
  for (CIQRCodeFeature *feature in features) {
    if (![feature respondsToSelector:@selector(messageString)]) continue;
    NSString *payload = feature.messageString;
    if (payload.length == 0) continue;
    id object = [gTrailMetadataClass alloc]; // no init: everything the app reads comes from the overrides
    objc_setAssociatedObject(object, kTrailMetaString, payload, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(object, kTrailMetaType, AVMetadataObjectTypeQRCode,
                             OBJC_ASSOCIATION_RETAIN);
    [objects addObject:object];
  }
  return objects;
}

// Metadata pump: same pattern as the frames one, but it runs detection before delivering. Longer interval
// (0.25s) because detection costs more than copying a buffer and no scanner needs 10Hz.
static NSMutableArray *gMetadataPumps = nil;
static const double TRAIL_META_INTERVAL_S = 0.25;

@interface TrailMetadataPump : NSObject
@property(nonatomic, weak) id output;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) dispatch_source_t timer;
@end

@implementation TrailMetadataPump

- (void)start {
  if (self.timer) return;
  dispatch_queue_t queue = self.queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
  self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW,
                           (uint64_t)(TRAIL_META_INTERVAL_S * NSEC_PER_SEC),
                           (uint64_t)(0.05 * NSEC_PER_SEC));
  __weak TrailMetadataPump *weakSelf = self;
  dispatch_source_set_event_handler(self.timer, ^{
    TrailMetadataPump *pump = weakSelf;
    if (!pump) return;
    id delegate = pump.delegate;
    id output = pump.output;
    if (!delegate || !output || !trail_camera_active()) return;
    if (![delegate respondsToSelector:@selector(captureOutput:didOutputMetadataObjects:fromConnection:)]) {
      return;
    }
    NSArray *objects = trail_metadata_objects_for_frame();
    if (objects.count == 0) return;
    [delegate captureOutput:output
        didOutputMetadataObjects:objects
                  fromConnection:trail_fake_connection()];
  });
  dispatch_resume(self.timer);
}

- (void)dealloc {
  if (_timer) dispatch_source_cancel(_timer);
}
@end

// ---------------------------------------------------------------------------
// Swizzles.
// ---------------------------------------------------------------------------

static IMP gOrigDefaultDevice = NULL;
static IMP gOrigDevicesWithMediaType = NULL;
static IMP gOrigAuthorizationStatus = NULL;
static IMP gOrigDeviceInputWithDevice = NULL;
static IMP gOrigCanAddInput = NULL;
static IMP gOrigAddInput = NULL;
static IMP gOrigStartRunning = NULL;
static IMP gOrigIsRunning = NULL;
static IMP gOrigCapturePhoto = NULL;
static IMP gOrigSetSampleBufferDelegate = NULL;
static IMP gOrigAddOutput = NULL;
static IMP gOrigCanAddOutput = NULL;
static IMP gOrigSetMetadataDelegate = NULL;
static IMP gOrigAvailableMetadataObjectTypes = NULL;
static IMP gOrigSetSession = NULL;
static IMP gOrigDefaultDeviceWithType = NULL;
static IMP gOrigDeviceWithUniqueID = NULL;
static IMP gOrigDiscoverySession = NULL;
static IMP gOrigDiscoveryDevices = NULL;
static IMP gOrigInitWithDevice = NULL;
static IMP gOrigPreviewInitWithSession = NULL;
static IMP gOrigRemoveInput = NULL;
static IMP gOrigRemoveOutput = NULL;
static IMP gOrigStopRunning = NULL;
static IMP gOrigPreviewTransformedMetadata = NULL;
static IMP gOrigOutputTransformedMetadata = NULL;

static id trail_default_device(id self, SEL _cmd, AVMediaType mediaType) {
  if (trail_camera_active() && [mediaType isEqualToString:AVMediaTypeVideo]) {
    return trail_fake_device(AVCaptureDevicePositionBack);
  }
  return ((id(*)(id, SEL, AVMediaType))gOrigDefaultDevice)(self, _cmd, mediaType);
}

static NSArray *trail_devices_with_media_type(id self, SEL _cmd, AVMediaType mediaType) {
  if (trail_camera_active() && [mediaType isEqualToString:AVMediaTypeVideo]) {
    return @[ trail_fake_device(AVCaptureDevicePositionBack),
              trail_fake_device(AVCaptureDevicePositionFront) ];
  }
  return ((NSArray * (*)(id, SEL, AVMediaType))gOrigDevicesWithMediaType)(self, _cmd, mediaType);
}

/**
 * MODERN discovery. A present-day app — Swift, ObjC or an RN native module, it makes no difference,
 * since the camera is always AVFoundation — does not enumerate with `devicesWithMediaType:`: it asks for
 * `defaultDeviceWithDeviceType:mediaType:position:` or builds a `DiscoverySession`. Without these
 * swizzles, an app that asked for the FRONT camera (liveness) concluded "this device has no front camera".
 *
 * Both positions return the SAME injected frame — it is a single source, not two simulated lenses.
 * That is honest: Trail injects what the user chose, and the position exists so the app finds the
 * device it is looking for.
 */
static id trail_default_device_with_type(id self, SEL _cmd, AVCaptureDeviceType deviceType,
                                         AVMediaType mediaType, AVCaptureDevicePosition position) {
  TRAIL_CAM_LOG("defaultDeviceWithType: position=%ld", (long)position);
  if (trail_camera_active() && [mediaType isEqualToString:AVMediaTypeVideo]) {
    return trail_fake_device(position);
  }
  return ((id(*)(id, SEL, AVCaptureDeviceType, AVMediaType, AVCaptureDevicePosition))
              gOrigDefaultDeviceWithType)(self, _cmd, deviceType, mediaType, position);
}

/** `deviceWithUniqueID:` closes the loop for whoever stored the `uniqueID` and asks for the device back. */
static id trail_device_with_unique_id(id self, SEL _cmd, NSString *uniqueID) {
  if (trail_camera_active() && [uniqueID isKindOfClass:[NSString class]]) {
    if ([uniqueID isEqualToString:@"trail-synthetic-camera-front"]) {
      return trail_fake_device(AVCaptureDevicePositionFront);
    }
    if ([uniqueID isEqualToString:@"trail-synthetic-camera-back"]) {
      return trail_fake_device(AVCaptureDevicePositionBack);
    }
  }
  return ((id(*)(id, SEL, NSString *))gOrigDeviceWithUniqueID)(self, _cmd, uniqueID);
}

/**
 * A `DiscoverySession` does not expose the REQUESTED position, and that is what decides what `-devices` should
 * return. So we store the request in the object itself (associated object) in the factory and read it in
 * `-devices`. Swizzling `-devices` of the REAL object (instead of returning a fake object) keeps all
 * the rest of Apple's behavior — including `supportedMultiCamDeviceSets`.
 */
static const void *kTrailDiscoveryPositionKey = &kTrailDiscoveryPositionKey;
static const void *kTrailDiscoveryVideoKey = &kTrailDiscoveryVideoKey;

static id trail_discovery_session(id self, SEL _cmd, NSArray *deviceTypes, AVMediaType mediaType,
                                  AVCaptureDevicePosition position) {
  id session = ((id(*)(id, SEL, NSArray *, AVMediaType, AVCaptureDevicePosition))
                    gOrigDiscoverySession)(self, _cmd, deviceTypes, mediaType, position);
  if (session) {
    objc_setAssociatedObject(session, kTrailDiscoveryPositionKey, @(position),
                             OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(session, kTrailDiscoveryVideoKey,
                             @([mediaType isEqualToString:AVMediaTypeVideo]),
                             OBJC_ASSOCIATION_RETAIN);
  }
  return session;
}

static NSArray *trail_discovery_devices(id self, SEL _cmd) {
  TRAIL_CAM_LOG("discovery devices");
  NSArray *original = ((NSArray * (*)(id, SEL)) gOrigDiscoveryDevices)(self, _cmd);
  if (!trail_camera_active()) return original;
  NSNumber *video = objc_getAssociatedObject(self, kTrailDiscoveryVideoKey);
  // Session created before the swizzle (or for audio): we leave it alone.
  if (video && !video.boolValue) return original;
  NSNumber *wanted = objc_getAssociatedObject(self, kTrailDiscoveryPositionKey);
  AVCaptureDevicePosition position =
      wanted ? (AVCaptureDevicePosition)wanted.integerValue : AVCaptureDevicePositionUnspecified;
  if (position == AVCaptureDevicePositionUnspecified) {
    return @[
      trail_fake_device(AVCaptureDevicePositionBack),
      trail_fake_device(AVCaptureDevicePositionFront)
    ];
  }
  return @[ trail_fake_device(position) ];
}

static AVAuthorizationStatus trail_authorization_status(id self, SEL _cmd, AVMediaType mediaType) {
  if (trail_camera_active() && [mediaType isEqualToString:AVMediaTypeVideo]) {
    // The app has to believe it HAS permission; the simulator's real permission (TCC) is still
    // the business of the `permissions` capability, not of the camera.
    return AVAuthorizationStatusAuthorized;
  }
  return ((AVAuthorizationStatus(*)(id, SEL, AVMediaType))gOrigAuthorizationStatus)(self, _cmd,
                                                                                   mediaType);
}

static id trail_device_input_with_device(id self, SEL _cmd, id device, NSError **outError) {
  if (trail_camera_active() && [device isKindOfClass:[TrailFakeCaptureDevice class]]) {
    TrailFakeCaptureInput *input = [TrailFakeCaptureInput alloc];
    input.trailDevice = device;
    if (outError) *outError = nil;
    return input;
  }
  return ((id(*)(id, SEL, id, NSError **))gOrigDeviceInputWithDevice)(self, _cmd, device, outError);
}

/**
 * `-initWithDevice:error:`. The class factory covers ObjC; SWIFT calls the INIT
 * (`try AVCaptureDeviceInput(device:)` imports as `initWithDevice:error:`), so without this
 * swizzle a Swift app went into Apple's REAL init with our device — which validates the device
 * against the Simulator's nonexistent capture graph.
 */
static id __attribute__((ns_returns_retained))
trail_input_init_with_device(id self, SEL _cmd, id device, NSError **outError) {
  TRAIL_CAM_LOG("input initWithDevice: %{public}s", class_getName([device class]));
  if (trail_camera_active() && [device isKindOfClass:[TrailFakeCaptureDevice class]]) {
    // The `self` that came from the real `alloc` is discarded: we return our shell. We do not pass it to
    // Apple's init — that is what would refuse the device.
    TrailFakeCaptureInput *input = [TrailFakeCaptureInput alloc];
    input.trailDevice = device;
    if (outError) *outError = nil;
    return input;
  }
  // Init convention preserved by hand: the return comes back +1 and ARC must not retain it again.
  void *raw = ((void *(*)(id, SEL, id, NSError **))gOrigInitWithDevice)(self, _cmd, device, outError);
  return (__bridge_transfer id)raw;
}

static BOOL trail_can_add_input(id self, SEL _cmd, id input) {
  TRAIL_CAM_LOG("session canAddInput: %{public}s", class_getName([input class]));
  if (trail_camera_active() && [input isKindOfClass:[TrailFakeCaptureInput class]]) return YES;
  return ((BOOL(*)(id, SEL, id))gOrigCanAddInput)(self, _cmd, input);
}

static void trail_add_input(id self, SEL _cmd, id input) {
  TRAIL_CAM_LOG("session addInput: %{public}s", class_getName([input class]));
  if (trail_camera_active() && [input isKindOfClass:[TrailFakeCaptureInput class]]) {
    // A real session would refuse our input; we store the association and do not forward it.
    objc_setAssociatedObject(self, "trailInput", input, OBJC_ASSOCIATION_RETAIN);
    return;
  }
  ((void (*)(id, SEL, id))gOrigAddInput)(self, _cmd, input);
}

/**
 * Counterpart of `addInput:`. Our input NEVER entered the real session, so telling Apple to
 * remove it kills the process INSIDE `-[AVCaptureSession removeInput:]` — no exception, the log
 * just ends there. Found when switching cameras (the sample app's `Flip` took the app down):
 * switching lenses is removing the old input and adding the new one.
 */
static void trail_remove_input(id self, SEL _cmd, id input) {
  TRAIL_CAM_LOG("session removeInput: %{public}s", class_getName([input class]));
  if (trail_camera_active() && [input isKindOfClass:[TrailFakeCaptureInput class]]) {
    id current = objc_getAssociatedObject(self, "trailInput");
    if (current == input) objc_setAssociatedObject(self, "trailInput", nil, OBJC_ASSOCIATION_RETAIN);
    return;
  }
  ((void (*)(id, SEL, id))gOrigRemoveInput)(self, _cmd, input);
}

static void trail_start_running(id self, SEL _cmd) {
  if (trail_camera_active() && objc_getAssociatedObject(self, "trailInput")) {
    // Without hardware, a real `startRunning` would emit a runtime error; the session is our shell.
    [trail_capture_tracker(self, YES) markRunning:YES];
    return;
  }
  ((void (*)(id, SEL))gOrigStartRunning)(self, _cmd);
}

static void trail_stop_running(id self, SEL _cmd) {
  TrailCaptureSessionTracker *tracker = trail_capture_tracker(self, NO);
  if (tracker) {
    [tracker markRunning:NO];
  }
  if (trail_camera_active() && objc_getAssociatedObject(self, "trailInput")) {
    return;
  }
  ((void (*)(id, SEL))gOrigStopRunning)(self, _cmd);
}

/**
 * `isRunning` follows the shell: `NO` before `startRunning`, `YES` while running, `NO` after
 * `stopRunning`. Apps that do `if (!session.isRunning) { [session startRunning]; }` need to see
 * `NO` before starting.
 */
static BOOL trail_session_is_running(id self, SEL _cmd) {
  if (trail_camera_active() && objc_getAssociatedObject(self, "trailInput")) {
    TrailCaptureSessionTracker *tracker = trail_capture_tracker(self, NO);
    return tracker ? tracker.running : NO;
  }
  return ((BOOL(*)(id, SEL))gOrigIsRunning)(self, _cmd);
}

// PREVIEW pump. Before, `contents` was set ONCE, when the app assigned the session: with a
// static source nobody noticed, but with live video/webcam the app showed the first image
// frozen while the real frames kept arriving at the delegate — it looked like "the camera serves a
// static image". Now a timer per layer redraws while the source changes.
//
// Deliberate division of labor: the COPY (CGImage of the buffer, ~3.7 MB at 720p) happens on a
// background queue, and only the assignment to `layer.contents` goes back to main — CoreAnimation wants
// main, and copying there at 30fps was exactly the kind of thing that already hung the app's main
// thread.
static NSMutableArray *gPreviewPumps = nil;

// Warning: the pixels do NOT go into the `contents` of the `AVCaptureVideoPreviewLayer` itself: it renders
// through its own internal path and IGNORES the `contents` we write — the log showed painting
// happening with a blank screen. So we add a sublayer of our own and paint on it,
// keeping its geometry glued to the app's layer.
@interface TrailPreviewPump : NSObject
@property(nonatomic, weak) CALayer *layer;
@property(nonatomic, strong) CALayer *canvas;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, assign) uint32_t lastSeq;
@property(nonatomic, assign) BOOL wasAttached;
@end

@implementation TrailPreviewPump

- (void)start {
  if (self.timer) return;
  dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
  self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW,
                            (uint64_t)(TRAIL_PREVIEW_PUMP_INTERVAL_S * NSEC_PER_SEC),
                            (uint64_t)(0.005 * NSEC_PER_SEC));
  __weak TrailPreviewPump *weakSelf = self;
  dispatch_source_set_event_handler(self.timer, ^{
    TrailPreviewPump *pump = weakSelf;
    if (!pump) return;
    CALayer *layer = pump.layer;
    // A layer that left the tree (the app changed screen/lens and created another) must not keep
    // spending ticks: without this the pumps piled up — three painting at the same time in the sample app.
    // Only applies AFTER it has entered the tree: at attach the layer usually has no superlayer yet.
    if (layer.superlayer) pump.wasAttached = YES;
    if (layer && pump.wasAttached && !layer.superlayer) {
      [pump stop];
      @synchronized(gPreviewPumps) {
        [gPreviewPumps removeObject:pump];
      }
      return;
    }
    if (!layer) {
      // The app released the preview: the timer dies with the pump (no redrawing a ghost layer).
      [pump stop];
      @synchronized(gPreviewPumps) {
        [gPreviewPumps removeObject:pump];
      }
      return;
    }
    if (!trail_camera_active()) return;
    CALayer *canvas = pump.canvas;
    if (!canvas) return;
    const uint32_t seq = trail_camera_current_seq();
    // A static source writes `seq` once: without this shortcut we would spend one copy per tick to
    // paint exactly the same pixel. The geometry, on the other hand, is readjusted every tick — the app's
    // layer is born with zero bounds and is only sized later by layout.
    const BOOL painted = canvas.contents != nil;
    if (seq != 0 && seq == pump.lastSeq && painted) {
      dispatch_async(dispatch_get_main_queue(), ^{ canvas.frame = layer.bounds; });
      return;
    }
    CGImageRef image = trail_camera_current_image();
    if (!image) return;
    pump.lastSeq = seq;
    dispatch_async(dispatch_get_main_queue(), ^{
      canvas.frame = layer.bounds;
      // Gravity/scale reasserted HERE, on the main thread, together with contents: set only at creation
      // (off main) the preview came out letterboxed instead of filling like a real camera.
      canvas.contentsGravity = kCAGravityResizeAspectFill;
      canvas.contentsScale = layer.contentsScale;
      canvas.contents = (__bridge id)image;
      TRAIL_CAM_LOG("preview paint: layer=%p canvas=%p seq=%u bounds=%.0fx%.0f", layer, canvas, seq,
                    layer.bounds.size.width, layer.bounds.size.height);
      CGImageRelease(image);
    });
  });
  dispatch_resume(self.timer);
}

- (void)stop {
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
  CALayer *canvas = _canvas;
  if (canvas) {
    _canvas = nil;
    // Without this, our frozen pixel layer is left on top of the app's preview.
    dispatch_async(dispatch_get_main_queue(), ^{ [canvas removeFromSuperlayer]; });
  }
}

- (void)dealloc {
  [self stop];
}
@end

/** Preview: instead of hardware video, a sublayer of ours receives Trail's frames. */
static void trail_preview_attach(CALayer *layer, id session) {
  TRAIL_CAM_LOG("preview attach: layer=%p class=%{public}s session=%p active=%d", layer,
                layer ? class_getName([layer class]) : "nil", session, trail_camera_active());
  if (!trail_camera_active() || !layer || !session) return;

  static dispatch_once_t once;
  dispatch_once(&once, ^{ gPreviewPumps = [NSMutableArray array]; });
  @synchronized(gPreviewPumps) {
    for (TrailPreviewPump *existing in gPreviewPumps) {
      // Reassigning the session on the SAME layer must not accumulate timers (or sublayers).
      if (existing.layer == layer) return;
    }
    CALayer *canvas = [CALayer layer];
    canvas.contentsGravity = kCAGravityResizeAspectFill;
    canvas.masksToBounds = YES;
    canvas.frame = layer.bounds;

    TrailPreviewPump *pump = [TrailPreviewPump new];
    pump.layer = layer;
    pump.canvas = canvas;
    // `lastSeq = 0`: the first tick MUST paint (attach no longer paints anything by itself).
    pump.lastSeq = 0;
    [gPreviewPumps addObject:pump];
    dispatch_async(dispatch_get_main_queue(), ^{ [layer addSublayer:canvas]; });
    [pump start];
  }
}

static void trail_preview_set_session(id self, SEL _cmd, id session) {
  ((void (*)(id, SEL, id))gOrigSetSession)(self, _cmd, session);
  trail_preview_attach((CALayer *)self, session);
}

/**
 * `-initWithSession:`. Swizzling only the SETTER left the preview BLACK on the most common path
 * of a modern app: `AVCaptureVideoPreviewLayer(session:)` (what `expo-camera` does) builds the
 * layer through the INIT and never goes through `setSession:`. Same init/setter pair as `AVCaptureDeviceInput`.
 */
static id __attribute__((ns_returns_retained))
trail_preview_init_with_session(id self, SEL _cmd, id session) {
  // `void *` + `__bridge_transfer`: Apple's init returns +1 and whoever called init expects +1. If we
  // let ARC treat the return as +0, the object gets an extra retain/autorelease — that exact
  // convention break is what took the app down on Flip (input over-release).
  void *raw = ((void *(*)(id, SEL, id))gOrigPreviewInitWithSession)(self, _cmd, session);
  id layer = (__bridge_transfer id)raw;
  if (layer) trail_preview_attach((CALayer *)layer, session);
  return layer;
}

/**
 * `transformedMetadataObjectForMetadataObject:`. The app converts the code's coordinates
 * to preview space BEFORE emitting the result — and `expo-camera` REPLACES the object with the
 * transformed one (`MetaDataDelegate.swift`: `codeMetadata = previewLayer.transformedMetadataObject(...)`).
 * The real implementation does not know our object and returns nil, so the QR was detected and
 * silently dropped: the app's counter stuck at "none yet" while the system decoder
 * found the code on every tick. We return our object with the bounds in the layer's space.
 */
static id trail_preview_transformed_metadata(id self, SEL _cmd, id object) {
  if (trail_camera_active() && gTrailMetadataClass &&
      [object isKindOfClass:gTrailMetadataClass]) {
    CGRect frame = [(CALayer *)self bounds];
    CGRect bounds = CGRectMake(CGRectGetMinX(frame) + frame.size.width * 0.25,
                               CGRectGetMinY(frame) + frame.size.height * 0.25,
                               frame.size.width * 0.5, frame.size.height * 0.5);
    return trail_metadata_object_with_bounds(object, bounds);
  }
  return ((id(*)(id, SEL, id))gOrigPreviewTransformedMetadata)(self, _cmd, object);
}

/** Same story through the output (`AVCaptureOutput`), used by whoever has no preview layer. */
static id trail_output_transformed_metadata(id self, SEL _cmd, id object, id connection) {
  if (trail_camera_active() && gTrailMetadataClass &&
      [object isKindOfClass:gTrailMetadataClass]) {
    return object;
  }
  return ((id(*)(id, SEL, id, id))gOrigOutputTransformedMetadata)(self, _cmd, object, connection);
}


/**
 * Photo. The app calls `capturePhotoWithSettings:delegate:` and expects the delegate to be called
 * with an `AVCapturePhoto`. We deliver our duck-typed object with the injected image — without it,
 * "take photo" in the simulator returns the placeholder the framework/lib itself generates.
 */
static void trail_capture_photo(id self, SEL _cmd, id settings, id delegate) {
  if (!trail_camera_active()) {
    ((void (*)(id, SEL, id, id))gOrigCapturePhoto)(self, _cmd, settings, delegate);
    return;
  }
  CGImageRef image = trail_camera_current_image();
  if (!image) {
    ((void (*)(id, SEL, id, id))gOrigCapturePhoto)(self, _cmd, settings, delegate);
    return;
  }
  TrailFakePhoto *photo = [TrailFakePhoto alloc];
  TrailFakeResolvedPhotoSettings *resolved = [TrailFakeResolvedPhotoSettings alloc];
  resolved.trailUniqueID = [(AVCapturePhotoSettings *)settings uniqueID];
  resolved.trailPhotoDimensions =
      (CMVideoDimensions){(int32_t)CGImageGetWidth(image), (int32_t)CGImageGetHeight(image)};
  photo.trailImage = image; // ownership goes to the photo's associated object
  photo.trailResolvedSettings = resolved;
  CGImageRelease(image);    // the association retains; our local reference goes away
  // Delegate off the caller's thread, as real AVFoundation does.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    if ([delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)]) {
      [delegate captureOutput:self
          willCapturePhotoForResolvedSettings:photo.trailResolvedSettings];
    }
    if ([delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)]) {
      [delegate captureOutput:self didFinishProcessingPhoto:(id)photo error:nil];
    }
  });
}

/** Registers the frames delegate and starts pumping. */
static void trail_set_sample_buffer_delegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
  ((void (*)(id, SEL, id, dispatch_queue_t))gOrigSetSampleBufferDelegate)(self, _cmd, delegate,
                                                                         queue);
  if (!trail_camera_active() || !delegate) return;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ gVideoPumps = [NSMutableArray array]; });
  TrailVideoPump *pump = [TrailVideoPump new];
  pump.output = self;
  pump.delegate = delegate;
  pump.queue = queue;
  @synchronized(gVideoPumps) {
    [gVideoPumps addObject:pump];
  }
  [pump start];
}

/** Registers the metadata delegate and starts detecting over the injected frame. */
static void trail_set_metadata_delegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
  ((void (*)(id, SEL, id, dispatch_queue_t))gOrigSetMetadataDelegate)(self, _cmd, delegate, queue);
  if (!trail_camera_active() || !delegate) return;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ gMetadataPumps = [NSMutableArray array]; });
  TrailMetadataPump *pump = [TrailMetadataPump new];
  pump.output = self;
  pump.delegate = delegate;
  pump.queue = queue;
  @synchronized(gMetadataPumps) {
    [gMetadataPumps addObject:pump];
  }
  [pump start];
}

/**
 * The synthetic session does not connect the output to AVFoundation's real graph, so Apple's getter
 * returns an empty list. Apps rightly check that list before configuring the
 * scanner and concluded QR was unavailable. While the Trail camera is active we advertise only the
 * capability we actually deliver; outside it, the original getter is left untouched.
 */
static NSArray *trail_available_metadata_object_types(id self, SEL _cmd) {
  if (trail_camera_active()) return @[ AVMetadataObjectTypeQRCode ];
  return ((NSArray * (*)(id, SEL))gOrigAvailableMetadataObjectTypes)(self, _cmd);
}

static BOOL trail_can_add_output(id self, SEL _cmd, id output) {
  if (trail_camera_active() && objc_getAssociatedObject(self, "trailInput")) return YES;
  return ((BOOL(*)(id, SEL, id))gOrigCanAddOutput)(self, _cmd, output);
}

static void trail_add_output(id self, SEL _cmd, id output) {
  TRAIL_CAM_LOG("session addOutput: %{public}s", class_getName([output class]));
  // A session with our input is a shell: a real one would refuse/err without hardware. We store the output
  // to know the app registered it; delivery happens through the delegate (pump/photo).
  if (trail_camera_active() && objc_getAssociatedObject(self, "trailInput")) {
    objc_setAssociatedObject(output, "trailSession", self, OBJC_ASSOCIATION_ASSIGN);
    return;
  }
  ((void (*)(id, SEL, id))gOrigAddOutput)(self, _cmd, output);
}

/** Counterpart of `addOutput:`, for the same reason as `removeInput:`: it never entered the real session. */
static void trail_remove_output(id self, SEL _cmd, id output) {
  TRAIL_CAM_LOG("session removeOutput: %{public}s", class_getName([output class]));
  if (trail_camera_active() && objc_getAssociatedObject(output, "trailSession") == self) {
    objc_setAssociatedObject(output, "trailSession", nil, OBJC_ASSOCIATION_ASSIGN);
    return;
  }
  ((void (*)(id, SEL, id))gOrigRemoveOutput)(self, _cmd, output);
}

// ---------------------------------------------------------------------------
// Fake subclass hardening.
//
// With a REAL superclass, a selector we do not implement would fall into Apple's IMP running against zeroed
// ivars (we never call its init) — trading a type crash for a worse crash, inside
// AVFoundation. So: for every selector declared by the real superclass that OUR class
// does not implement, we install `_objc_msgForward`, which throws the call into the forwarding machinery and
// therefore into our `forwardInvocation:` (correct zero-fill even for struct/float returns, because
// the NSInvocation does the filling).
//
// All in pure C: this runs on the dyld path (constructor), where touching Foundation hangs the
// app's main thread ("MT did not respond in time").
// ---------------------------------------------------------------------------

extern void _objc_msgForward(void);
#if defined(__x86_64__)
extern void _objc_msgForward_stret(void);
#endif

/**
 * `dealloc` that skips Apple's chain and goes straight to `NSObject`.
 *
 * Letting the real `dealloc` run was the ugliest crash of all: SIGSEGV in `objc_release` INSIDE
 * `-[AVCaptureDeviceInput dealloc]` (the sample app's stack pointed at `CameraSessionManager.addDevice`
 * when switching lenses — that is where the old input is released). Apple releases internal state that never
 * existed, because we never called its init. Sending it to `NSObject`, the memory and the
 * ARC ivars of OUR class are freed normally (`object_dispose` runs the chain's `.cxx_destruct`
 * and clears the associated objects) without touching what belongs to Apple.
 */
static void trail_fake_dealloc(__unsafe_unretained id self, SEL _cmd) {
  struct objc_super target = {.receiver = self, .super_class = objc_getClass("NSObject")};
  ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&target, _cmd);
}

// Infrastructure selectors that must NOT become a no-op: identity (what makes `isKindOfClass:`
// tell the truth), memory and introspection. `dealloc` is left out of the sweep because it has its
// own handling (above) — neither Apple's IMP nor a no-op (a no-op would leak the object).
static const char *const kTrailSealKeep[] = {"dealloc",
                                             "init",
                                             "retain",
                                             "release",
                                             "autorelease",
                                             "retainCount",
                                             "_tryRetain",
                                             "_isDeallocating",
                                             "allowsWeakReference",
                                             "retainWeakReference",
                                             "class",
                                             "superclass",
                                             "self",
                                             "zone",
                                             "isProxy",
                                             "isKindOfClass:",
                                             "isMemberOfClass:",
                                             "respondsToSelector:",
                                             "conformsToProtocol:",
                                             "methodSignatureForSelector:",
                                             "forwardInvocation:",
                                             "forwardingTargetForSelector:",
                                             "doesNotRecognizeSelector:",
                                             "description",
                                             "debugDescription",
                                             "hash",
                                             "isEqual:",
                                             "copy",
                                             "mutableCopy",
                                             "copyWithZone:",
                                             "mutableCopyWithZone:",
                                             NULL};

static IMP trail_seal_forward_imp(const char *typeEncoding) {
#if defined(__x86_64__)
  // x86_64 (simulator on an Intel Mac) has a separate ABI for large struct returns; arm64 does not.
  if (typeEncoding && typeEncoding[0] == '{') {
    NSUInteger size = 0;
    NSGetSizeAndAlignment(typeEncoding, &size, NULL);
    if (size > 16) return (IMP)_objc_msgForward_stret;
  }
#else
  (void)typeEncoding;
#endif
  return (IMP)_objc_msgForward;
}

static void trail_seal_fake_subclass(Class fake) {
  if (!fake) return;
  Class root = objc_getClass("NSObject");
  for (Class cls = class_getSuperclass(fake); cls && cls != root; cls = class_getSuperclass(cls)) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) continue;
    for (unsigned int i = 0; i < count; i++) {
      SEL selector = method_getName(methods[i]);
      const char *name = sel_getName(selector);
      int keep = 0;
      for (const char *const *entry = kTrailSealKeep; *entry; entry++) {
        if (strcmp(name, *entry) == 0) {
          keep = 1;
          break;
        }
      }
      if (keep) continue;
      const char *types = method_getTypeEncoding(methods[i]);
      // `class_addMethod` only adds when OUR class does not implement the selector yet — it is the
      // "our override wins" filter itself, with no need to build a set.
      class_addMethod(fake, selector, trail_seal_forward_imp(types), types);
    }
    free(methods);
  }
  // Only enters if our class does not declare `dealloc` — none does, precisely so this
  // path holds (ownership of our resources lives in an associated object).
  // `sel_registerName` because ARC forbids `@selector(dealloc)`.
  class_addMethod(fake, sel_registerName("dealloc"), (IMP)trail_fake_dealloc, "v@:");
}

static void trail_swizzle_class_method(Class cls, SEL selector, IMP replacement, IMP *original) {
  Method method = class_getClassMethod(cls, selector);
  if (!method) return;
  *original = method_getImplementation(method);
  method_setImplementation(method, replacement);
}

static void trail_swizzle_instance_method(Class cls, SEL selector, IMP replacement, IMP *original) {
  Method method = class_getInstanceMethod(cls, selector);
  if (!method) return;
  *original = method_getImplementation(method);
  method_setImplementation(method, replacement);
}

void trail_camera_install(void) {
  // Called from the constructor: only getenv (C) and the objc runtime. NO Foundation here.
  const char *cfg = getenv("TRAIL_CAMERA_CONFIG");
  if (!cfg || !cfg[0]) return; // no config = the camera never comes into play
  gCameraHooksInstalled = YES;
  // Hardening BEFORE any swizzle: no fake instance may exist with an inherited selector
  // still pointing at Apple's IMP.
  trail_seal_fake_subclass([TrailFakeCaptureDevice class]);
  trail_seal_fake_subclass([TrailFakeDeviceFormat class]);
  trail_seal_fake_subclass([TrailFakeCaptureInput class]);
  trail_seal_fake_subclass([TrailFakeResolvedPhotoSettings class]);
  trail_seal_fake_subclass([TrailFakePhoto class]);
  trail_seal_fake_subclass([TrailFakeConnection class]);
  {
    Class device = objc_getClass("AVCaptureDevice");
    if (device) {
      trail_swizzle_class_method(device, @selector(defaultDeviceWithMediaType:),
                                 (IMP)trail_default_device, &gOrigDefaultDevice);
      trail_swizzle_class_method(device, @selector(devicesWithMediaType:),
                                 (IMP)trail_devices_with_media_type, &gOrigDevicesWithMediaType);
      trail_swizzle_class_method(device, @selector(authorizationStatusForMediaType:),
                                 (IMP)trail_authorization_status, &gOrigAuthorizationStatus);
      // Modern discovery: without this, an app that asks for the FRONT camera by position does not find it.
      trail_swizzle_class_method(device,
                                 @selector(defaultDeviceWithDeviceType:mediaType:position:),
                                 (IMP)trail_default_device_with_type, &gOrigDefaultDeviceWithType);
      trail_swizzle_class_method(device, @selector(deviceWithUniqueID:),
                                 (IMP)trail_device_with_unique_id, &gOrigDeviceWithUniqueID);
    }

    Class discovery = objc_getClass("AVCaptureDeviceDiscoverySession");
    if (discovery) {
      trail_swizzle_class_method(discovery,
                                 @selector(discoverySessionWithDeviceTypes:mediaType:position:),
                                 (IMP)trail_discovery_session, &gOrigDiscoverySession);
      trail_swizzle_instance_method(discovery, @selector(devices), (IMP)trail_discovery_devices,
                                    &gOrigDiscoveryDevices);
    }

    Class input = objc_getClass("AVCaptureDeviceInput");
    if (input) {
      trail_swizzle_class_method(input, @selector(deviceInputWithDevice:error:),
                                 (IMP)trail_device_input_with_device, &gOrigDeviceInputWithDevice);
      // Swift path: `AVCaptureDeviceInput(device:)` is an init, not a factory.
      trail_swizzle_instance_method(input, @selector(initWithDevice:error:),
                                    (IMP)trail_input_init_with_device, &gOrigInitWithDevice);
    }

    Class session = objc_getClass("AVCaptureSession");
    if (session) {
      trail_swizzle_instance_method(session, @selector(canAddInput:), (IMP)trail_can_add_input,
                                    &gOrigCanAddInput);
      trail_swizzle_instance_method(session, @selector(addInput:), (IMP)trail_add_input,
                                    &gOrigAddInput);
      trail_swizzle_instance_method(session, @selector(startRunning), (IMP)trail_start_running,
                                    &gOrigStartRunning);
      trail_swizzle_instance_method(session, @selector(stopRunning), (IMP)trail_stop_running,
                                    &gOrigStopRunning);
      trail_swizzle_instance_method(session, @selector(isRunning), (IMP)trail_session_is_running,
                                    &gOrigIsRunning);
      trail_swizzle_instance_method(session, @selector(canAddOutput:), (IMP)trail_can_add_output,
                                    &gOrigCanAddOutput);
      trail_swizzle_instance_method(session, @selector(addOutput:), (IMP)trail_add_output,
                                    &gOrigAddOutput);
      // Removal pairs: switching lenses removes the input/output that Apple never saw.
      trail_swizzle_instance_method(session, @selector(removeInput:), (IMP)trail_remove_input,
                                    &gOrigRemoveInput);
      trail_swizzle_instance_method(session, @selector(removeOutput:), (IMP)trail_remove_output,
                                    &gOrigRemoveOutput);
    }

    Class photoOutput = objc_getClass("AVCapturePhotoOutput");
    if (photoOutput) {
      trail_swizzle_instance_method(photoOutput, @selector(capturePhotoWithSettings:delegate:),
                                    (IMP)trail_capture_photo, &gOrigCapturePhoto);
    }

    Class metadataOutput = objc_getClass("AVCaptureMetadataOutput");
    if (metadataOutput) {
      trail_swizzle_instance_method(metadataOutput, @selector(availableMetadataObjectTypes),
                                    (IMP)trail_available_metadata_object_types,
                                    &gOrigAvailableMetadataObjectTypes);
      trail_swizzle_instance_method(metadataOutput, @selector(setMetadataObjectsDelegate:queue:),
                                    (IMP)trail_set_metadata_delegate, &gOrigSetMetadataDelegate);
    }

    Class videoOutput = objc_getClass("AVCaptureVideoDataOutput");
    if (videoOutput) {
      trail_swizzle_instance_method(videoOutput, @selector(setSampleBufferDelegate:queue:),
                                    (IMP)trail_set_sample_buffer_delegate,
                                    &gOrigSetSampleBufferDelegate);
    }

    Class preview = objc_getClass("AVCaptureVideoPreviewLayer");
    if (preview) {
      trail_swizzle_instance_method(preview, @selector(setSession:),
                                    (IMP)trail_preview_set_session, &gOrigSetSession);
      // Modern app path: the layer is born through the init, not through the setter.
      trail_swizzle_instance_method(preview, @selector(initWithSession:),
                                    (IMP)trail_preview_init_with_session,
                                    &gOrigPreviewInitWithSession);
      trail_swizzle_instance_method(preview, @selector(transformedMetadataObjectForMetadataObject:),
                                    (IMP)trail_preview_transformed_metadata,
                                    &gOrigPreviewTransformedMetadata);
    }

    Class output = objc_getClass("AVCaptureOutput");
    if (output) {
      trail_swizzle_instance_method(
          output, @selector(transformedMetadataObjectForMetadataObject:connection:),
          (IMP)trail_output_transformed_metadata, &gOrigOutputTransformedMetadata);
    }
  }
}
