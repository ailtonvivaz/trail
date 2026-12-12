#import "TrailMicrophoneInput.h"
#import "TrailHooksGate.h"
#import <objc/runtime.h>
#include <stdatomic.h>

// The engine owns the tap. The native graph supplies its clock, format and frame
// count. The first callback after a successful start opens the selected input.
@interface TrailInputTap : NSObject
- (instancetype)initWithEngine:(AVAudioEngine *)engine;
- (void)resume;
- (void)suspendFinishing:(BOOL)finish;
- (AVAudioNodeTapBlock)wrap:(AVAudioNodeTapBlock)block;
@end

@implementation TrailInputTap {
  __weak AVAudioEngine *_engine;
  TrailMicrophoneInput *_input;
  dispatch_queue_t _reader;
  dispatch_queue_t _delivery;
  dispatch_semaphore_t _slots;
  // Odd while running. Invalidate outstanding callbacks across a pause and resume.
  atomic_uint _generation;
  atomic_bool _native;
  atomic_bool _pausePending;
}

- (instancetype)initWithEngine:(AVAudioEngine *)engine {
  if ((self = [super init])) {
    _engine = engine;
    _input = [TrailMicrophoneInput new];
    _reader = dispatch_queue_create("app.trail.microphone.input", DISPATCH_QUEUE_SERIAL);
    _delivery = dispatch_queue_create("app.trail.microphone.tap", DISPATCH_QUEUE_SERIAL);
    _slots = dispatch_semaphore_create(2);
    atomic_init(&_generation, engine.isRunning ? 1 : 0);
    atomic_init(&_native, !trail_microphone_enabled());
    atomic_init(&_pausePending, false);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(interrupted:) name:AVAudioEngineConfigurationChangeNotification
                 object:engine];
    [center addObserver:self selector:@selector(interrupted:) name:AVAudioSessionInterruptionNotification
                 object:nil];
  }
  return self;
}

- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
  TrailMicrophoneInput *input = _input;
  dispatch_async(_reader, ^{ [input stop]; });
}

- (void)interrupted:(NSNotification *)notification {
  NSNumber *type = notification.userInfo[AVAudioSessionInterruptionTypeKey];
  if (type && type.unsignedIntegerValue != AVAudioSessionInterruptionTypeBegan) return;
  [self suspendFinishing:NO];
}

- (void)resume {
  @synchronized (self) {
    if (atomic_load(&_generation) & 1) return;
    // An app can keep the same tap installed across stop, off and a new selection.
    atomic_store(&_native, !trail_microphone_enabled());
    atomic_fetch_or(&_generation, 1);
  }
}

- (void)suspendFinishing:(BOOL)finish {
  @synchronized (self) {
    if (atomic_load(&_generation) & 1) atomic_fetch_add(&_generation, 1);
    TrailMicrophoneInput *input = _input;
    dispatch_async(_reader, ^{
      if (finish) [input stop];
      else [input pause];
    });
  }
}

- (BOOL)canDeliver:(unsigned)generation {
  return generation == atomic_load(&_generation) && _engine != nil;
}

- (void)submit:(AVAudioPCMBuffer *)buffer at:(AVAudioTime *)when to:(AVAudioNodeTapBlock)block {
  unsigned generation = atomic_load(&_generation);
  AVAudioFrameCount frames = buffer.frameLength;
  if (!(generation & 1) || !frames) return;
  if (atomic_load(&_native)) {
    block(buffer, when);
    return;
  }
  if (dispatch_semaphore_wait(_slots, DISPATCH_TIME_NOW)) {
    // Stop reading while the client is blocked. Coalesce repeated render callbacks.
    if (!atomic_exchange(&_pausePending, true)) {
      dispatch_async(_reader, ^{
        if (generation == atomic_load(&self->_generation)) [self->_input pause];
        atomic_store(&self->_pausePending, false);
      });
    }
    return;
  }
  // Never keep the engine's render buffer or do file I/O on its callback thread.
  AVAudioFormat *format = buffer.format;
  dispatch_async(_reader, ^{
    @autoreleasepool {
      AVAudioEngine *engine = self->_engine;
      if (generation != atomic_load(&self->_generation)) {
        dispatch_semaphore_signal(self->_slots);
        return;
      }
      if (!engine.isRunning) {
        [self->_input pause];
        dispatch_semaphore_signal(self->_slots);
        return;
      }
      AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
      pcm.frameLength = frames;
      if (!pcm || !format.isStandard || engine.isInManualRenderingMode ||
          AVAudioApplication.sharedInstance.recordPermission != AVAudioApplicationRecordPermissionGranted ||
          ![self->_input fill:pcm]) {
        [self->_input stop];
        dispatch_semaphore_signal(self->_slots);
        return;
      }
      // A slow or reentrant app callback must never hold the microphone open.
      __weak TrailInputTap *tap = self;
      dispatch_semaphore_t slots = self->_slots;
      NSString *selection = self->_input.liveDirectory;
      dispatch_async(self->_delivery, ^{
        if ((!selection || trail_microphone_current(selection)) && [tap canDeliver:generation]) {
          block(pcm, when);
        }
        dispatch_semaphore_signal(slots);
      });
    }
  });
}

- (AVAudioNodeTapBlock)wrap:(AVAudioNodeTapBlock)block {
  __weak TrailInputTap *tap = self;
  return ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    [tap submit:buffer at:when to:block];
  };
}
@end

static char trailInputTapKey;

static TrailInputTap *trail_tap(AVAudioEngine *engine) {
  return objc_getAssociatedObject(engine, &trailInputTapKey);
}

static TrailInputTap *trail_prepare_tap(AVAudioInputNode *node, AVAudioNodeBus bus,
                                        AVAudioFormat *format, AVAudioNodeTapBlock block) {
  AVAudioEngine *engine = node.engine;
  if (bus != 0 || !engine || !block || (format && !format.isStandard) ||
      trail_tap(engine) || !trail_gate_active() || engine.isInManualRenderingMode) return nil;
  TrailInputTap *tap = [[TrailInputTap alloc] initWithEngine:engine];
  objc_setAssociatedObject(engine, &trailInputTapKey, tap, OBJC_ASSOCIATION_RETAIN);
  return tap;
}

static void trail_remove_tap(AVAudioEngine *engine) {
  TrailInputTap *tap = trail_tap(engine);
  if (!tap) return;
  [tap suspendFinishing:YES];
  objc_setAssociatedObject(engine, &trailInputTapKey, nil, OBJC_ASSOCIATION_RETAIN);
}

@implementation AVAudioInputNode (TrailMicrophone)
- (void)trail_installTapOnBus:(AVAudioNodeBus)bus bufferSize:(AVAudioFrameCount)size
                       format:(AVAudioFormat *)format block:(AVAudioNodeTapBlock)block {
  TrailInputTap *tap = trail_prepare_tap(self, bus, format, block);
  [self trail_installTapOnBus:bus bufferSize:size format:format block:[tap wrap:block] ?: block];
}

- (BOOL)trail_installTapOnBus:(AVAudioNodeBus)bus bufferSize:(AVAudioFrameCount)size
                       format:(AVAudioFormat *)format error:(NSError **)error block:(AVAudioNodeTapBlock)block {
  TrailInputTap *tap = trail_prepare_tap(self, bus, format, block);
  BOOL installed = [self trail_installTapOnBus:bus bufferSize:size format:format error:error
                                         block:[tap wrap:block] ?: block];
  if (!installed && tap) trail_remove_tap(self.engine);
  return installed;
}

- (void)trail_removeTapOnBus:(AVAudioNodeBus)bus {
  if (bus == 0) trail_remove_tap(self.engine);
  [self trail_removeTapOnBus:bus];
}
@end

@implementation AVAudioEngine (TrailMicrophone)
- (BOOL)trail_startAndReturnError:(NSError **)error {
  BOOL started = [self trail_startAndReturnError:error];
  if (started) [trail_tap(self) resume];
  return started;
}

- (void)trail_pause {
  [trail_tap(self) suspendFinishing:NO];
  [self trail_pause];
}

- (void)trail_stop {
  [trail_tap(self) suspendFinishing:YES];
  [self trail_stop];
}
@end

static void trail_exchange(Class cls, const char *original, const char *replacement) {
  if (!cls) return;
  SEL selector = sel_registerName(original);
  Method method = class_getInstanceMethod(cls, selector);
  Method hook = class_getInstanceMethod(cls, sel_registerName(replacement));
  if (!method || !hook) return;
  // The input node inherits its tap methods. Leave every other AVAudioNode alone.
  if (class_addMethod(cls, selector, method_getImplementation(hook), method_getTypeEncoding(method))) {
    method_setImplementation(hook, method_getImplementation(method));
  } else {
    method_exchangeImplementations(method, hook);
  }
}

void trail_microphone_engine_install(void) {
  Class node = objc_getClass("AVAudioInputNode");
  trail_exchange(node, "installTapOnBus:bufferSize:format:block:",
                 "trail_installTapOnBus:bufferSize:format:block:");
  trail_exchange(node, "installTapOnBus:bufferSize:format:error:block:",
                 "trail_installTapOnBus:bufferSize:format:error:block:");
  trail_exchange(node, "removeTapOnBus:", "trail_removeTapOnBus:");
  Class engine = objc_getClass("AVAudioEngine");
  trail_exchange(engine, "startAndReturnError:", "trail_startAndReturnError:");
  trail_exchange(engine, "pause", "trail_pause");
  trail_exchange(engine, "stop", "trail_stop");
}
