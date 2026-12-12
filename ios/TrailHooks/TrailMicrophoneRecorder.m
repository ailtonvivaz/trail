#import "TrailMicrophoneInput.h"
#import "TrailHooksGate.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioFile.h>
#import <objc/runtime.h>
#include <math.h>

// Keep the app's recorder, delegate and file format. Only the transport changes.
// All mutations, including timer ticks, are serialized on the recording object.
@interface TrailRecorder : NSObject
@property(nonatomic) BOOL nativePaused;
@property(nonatomic) BOOL nativePrepared;
- (instancetype)initWithRecorder:(AVAudioRecorder *)recorder settings:(NSDictionary *)settings;
- (BOOL)isPrepared;
- (BOOL)hasStarted;
- (BOOL)prepare;
- (BOOL)recordAtTime:(NSTimeInterval)time duration:(NSTimeInterval)duration;
- (void)writeFromTimer:(dispatch_source_t)timer;
- (void)pause;
- (void)finishWithError:(NSError *)error;
- (BOOL)isRecording;
- (NSTimeInterval)currentTime;
- (float)powerForChannel:(NSUInteger)channel peak:(BOOL)peak;
@end

@implementation TrailRecorder {
  __weak AVAudioRecorder *_recorder;
  NSDictionary *_settings;
  AVAudioFile *_file;
  AVAudioPCMBuffer *_buffer;
  TrailMicrophoneInput *_input;
  dispatch_source_t _timer;
  AVAudioFramePosition _frames;
  AVAudioFramePosition _endFrame;
}

- (instancetype)initWithRecorder:(AVAudioRecorder *)recorder settings:(NSDictionary *)settings {
  if ((self = [super init])) {
    _recorder = recorder;
    // The native settings getter is only guaranteed after a native prepare.
    _settings = [settings copy];
  }
  return self;
}

- (void)dealloc {
  if (_timer) dispatch_source_cancel(_timer);
  [_input stop];
}

- (BOOL)isPrepared {
  @synchronized (self) {
    return _file != nil;
  }
}

- (BOOL)hasStarted {
  @synchronized (self) {
    return _input != nil;
  }
}

- (BOOL)prepare {
  @synchronized (self) {
    // A simulated recorder must respect the app's permission, including an unanswered prompt.
    if (AVAudioApplication.sharedInstance.recordPermission != AVAudioApplicationRecordPermissionGranted) {
      return NO;
    }
    if (_file) return YES;
    AVAudioRecorder *recorder = _recorder;
    if (!recorder.url.isFileURL) return NO;
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForWriting:recorder.url
                                                  settings:_settings
                                              commonFormat:AVAudioPCMFormatFloat32
                                               interleaved:NO
                                                     error:&error];
    if (!file) {
      NSLog(@"Trail microphone could not open recording (%@, %ld)", error.domain, (long)error.code);
      return NO;
    }
    AVAudioFormat *format = file.processingFormat;
    AVAudioFrameCount capacity = (AVAudioFrameCount)round(format.sampleRate * 0.02);
    _buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:capacity];
    if (!_buffer) return NO;
    _file = file;
    _frames = 0;
    return YES;
  }
}

- (BOOL)recordAtTime:(NSTimeInterval)time duration:(NSTimeInterval)duration {
  if (!isfinite(time) || !isfinite(duration) || duration < 0) return NO;
  @synchronized (self) {
    if (![self prepare]) return NO;
    double frames = duration * _buffer.format.sampleRate;
    if (frames >= INT64_MAX - _frames) return NO;
    _endFrame = duration > 0 ? _frames + MAX(1, llround(frames)) : INT64_MAX;
    if (_timer) return YES;

    double delay = MAX(0, time - NSProcessInfo.processInfo.systemUptime);
    if (delay >= (double)INT64_MAX / NSEC_PER_SEC) return NO;
    if (!_input) _input = [[TrailMicrophoneInput alloc] init];
    dispatch_queue_t queue = dispatch_queue_create("app.trail.microphone.recorder", DISPATCH_QUEUE_SERIAL);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                              20 * NSEC_PER_MSEC, NSEC_PER_MSEC);
    __weak TrailRecorder *weakSelf = self;
    __weak dispatch_source_t timer = _timer;
    dispatch_source_set_event_handler(_timer, ^{
      @autoreleasepool {
        [weakSelf writeFromTimer:timer];
      }
    });
    dispatch_resume(_timer);
    return YES;
  }
}

- (void)writeFromTimer:(dispatch_source_t)timer {
  @synchronized (self) {
    // A tick already submitted before pause must not advance a resumed recording.
    if (!timer || timer != _timer) return;
    _buffer.frameLength = (AVAudioFrameCount)MIN(_endFrame - _frames, _buffer.frameCapacity);
    NSError *error = nil;
    if (![_input fill:_buffer] || ![_file writeFromBuffer:_buffer error:&error]) {
      [self finishWithError:error ?: [NSError errorWithDomain:NSOSStatusErrorDomain
                                                       code:kAudioFileUnspecifiedError userInfo:nil]];
      return;
    }
    _frames += _buffer.frameLength;
    if (_frames >= _endFrame) [self finishWithError:nil];
  }
}

- (void)pause {
  @synchronized (self) {
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    [_input pause];
  }
}

- (void)finishWithError:(NSError *)error {
  @synchronized (self) {
    if (!_file) return;
    BOOL started = _timer || _input;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    [_input stop];
    _input = nil;
    if (@available(iOS 18.0, *)) [_file close];
    _file = nil;
    _buffer = nil;
    AVAudioRecorder *recorder = _recorder;
    if (!started || !recorder) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      id<AVAudioRecorderDelegate> delegate = recorder.delegate;
      if (error && [delegate respondsToSelector:@selector(audioRecorderEncodeErrorDidOccur:error:)]) {
        [delegate audioRecorderEncodeErrorDidOccur:recorder error:error];
      }
      if ([delegate respondsToSelector:@selector(audioRecorderDidFinishRecording:successfully:)]) {
        [delegate audioRecorderDidFinishRecording:recorder successfully:error == nil];
      }
    });
  }
}

- (BOOL)isRecording {
  @synchronized (self) {
    return _timer != nil;
  }
}

- (NSTimeInterval)currentTime {
  @synchronized (self) {
    return _buffer ? _frames / _buffer.format.sampleRate : 0;
  }
}

- (float)powerForChannel:(NSUInteger)channel peak:(BOOL)peak {
  @synchronized (self) {
    if (!_frames || !_timer || channel >= _buffer.format.channelCount) return -160;
    float *samples = _buffer.floatChannelData[channel];
    double value = 0;
    for (AVAudioFrameCount i = 0; i < _buffer.frameLength; ++i) {
      double sample = samples[i];
      value = peak ? fmax(value, fabs(sample)) : value + sample * sample;
    }
    if (!peak) value = sqrt(value / _buffer.frameLength);
    return (float)(20 * log10(fmax(value, 1e-8)));
  }
}
@end

static char trailRecorderKey;

static TrailRecorder *trail_recorder_state(AVAudioRecorder *recorder) {
  return objc_getAssociatedObject(recorder, &trailRecorderKey);
}

static TrailRecorder *trail_recording(AVAudioRecorder *recorder) {
  TrailRecorder *state = trail_recorder_state(recorder);
  return state.isPrepared ? state : nil;
}

static void trail_attach_recorder(AVAudioRecorder *recorder, NSDictionary *settings) {
  if (!recorder || !trail_gate_active()) return;
  TrailRecorder *recording = [[TrailRecorder alloc] initWithRecorder:recorder settings:settings];
  objc_setAssociatedObject(recorder, &trailRecorderKey, recording, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@interface AVAudioRecorder (TrailMicrophone)
- (BOOL)trail_isRecording;
- (void)trail_stop;
@end

// An app can reuse one recorder across source changes. Select the transport when
// recording starts, and keep it through a pause or a scheduled start.
static BOOL trail_begin(AVAudioRecorder *recorder, BOOL prepareOnly, NSTimeInterval time,
                        NSTimeInterval duration, BOOL (^native)(void)) {
  TrailRecorder *state = trail_recorder_state(recorder);
  if (!state) return native();
  @synchronized (state) {
    if (state.hasStarted ||
        (!state.nativePaused && ![recorder trail_isRecording] && trail_microphone_enabled())) {
      if (state.nativePrepared) {
        [recorder trail_stop];
        state.nativePrepared = NO;
      }
      return prepareOnly ? [state prepare] : [state recordAtTime:time duration:duration];
    }
    if (state.isPrepared) [state finishWithError:nil];
    BOOL success = native();
    if (success) {
      state.nativePrepared = prepareOnly;
      if (!prepareOnly) state.nativePaused = NO;
    }
    return success;
  }
}

@implementation AVAudioRecorder (TrailMicrophone)

- (instancetype)initTrailWithURL:(NSURL *)url settings:(NSDictionary *)settings error:(NSError **)error {
  self = [self initTrailWithURL:url settings:settings error:error];
  trail_attach_recorder(self, settings);
  return self;
}

- (instancetype)initTrailWithURL:(NSURL *)url format:(AVAudioFormat *)format error:(NSError **)error {
  self = [self initTrailWithURL:url format:format error:error];
  trail_attach_recorder(self, format.settings);
  return self;
}

- (BOOL)trail_prepareToRecord {
  return trail_begin(self, YES, 0, 0, ^BOOL{ return [self trail_prepareToRecord]; });
}

- (BOOL)trail_record {
  return trail_begin(self, NO, 0, 0, ^BOOL{ return [self trail_record]; });
}

- (BOOL)trail_recordForDuration:(NSTimeInterval)duration {
  return trail_begin(self, NO, 0, duration, ^BOOL{ return [self trail_recordForDuration:duration]; });
}

- (BOOL)trail_recordAtTime:(NSTimeInterval)time {
  return trail_begin(self, NO, time, 0, ^BOOL{ return [self trail_recordAtTime:time]; });
}

- (BOOL)trail_recordAtTime:(NSTimeInterval)time forDuration:(NSTimeInterval)duration {
  return trail_begin(self, NO, time, duration, ^BOOL{
    return [self trail_recordAtTime:time forDuration:duration];
  });
}

- (void)trail_stop {
  TrailRecorder *state = trail_recorder_state(self);
  @synchronized (state) {
    if (state.isPrepared) [state finishWithError:nil];
    else {
      state.nativePaused = NO;
      state.nativePrepared = NO;
      [self trail_stop];
    }
  }
}

- (void)trail_pause {
  TrailRecorder *state = trail_recorder_state(self);
  @synchronized (state) {
    if (state.isPrepared) [state pause];
    else {
      if (state && [self trail_isRecording]) state.nativePaused = YES;
      [self trail_pause];
    }
  }
}

- (BOOL)trail_isRecording {
  TrailRecorder *input = trail_recording(self);
  return input ? input.isRecording : [self trail_isRecording];
}

- (NSTimeInterval)trail_currentTime {
  TrailRecorder *input = trail_recording(self);
  return input ? input.currentTime : [self trail_currentTime];
}

- (NSTimeInterval)trail_deviceCurrentTime {
  TrailRecorder *state = trail_recorder_state(self);
  @synchronized (state) {
    if (state && (state.isPrepared || (!state.nativePaused && ![self trail_isRecording] && trail_microphone_enabled()))) {
      return NSProcessInfo.processInfo.systemUptime;
    }
    return [self trail_deviceCurrentTime];
  }
}

- (void)trail_updateMeters {
  if (!trail_recording(self)) [self trail_updateMeters];
}

- (float)trail_peakPowerForChannel:(NSUInteger)channel {
  TrailRecorder *input = trail_recording(self);
  return input ? [input powerForChannel:channel peak:YES] : [self trail_peakPowerForChannel:channel];
}

- (float)trail_averagePowerForChannel:(NSUInteger)channel {
  TrailRecorder *input = trail_recording(self);
  return input ? [input powerForChannel:channel peak:NO] : [self trail_averagePowerForChannel:channel];
}
@end

// Only the Objective-C runtime is safe here, before dyld releases its loader locks.
void trail_microphone_recorder_install(void) {
  Class recorder = objc_getClass("AVAudioRecorder");
  if (!recorder) return;
  const char *selectors[][2] = {
    {"initWithURL:settings:error:", "initTrailWithURL:settings:error:"},
    {"initWithURL:format:error:", "initTrailWithURL:format:error:"},
    {"prepareToRecord", "trail_prepareToRecord"},
    {"record", "trail_record"},
    {"recordAtTime:", "trail_recordAtTime:"},
    {"recordForDuration:", "trail_recordForDuration:"},
    {"recordAtTime:forDuration:", "trail_recordAtTime:forDuration:"},
    {"pause", "trail_pause"},
    {"stop", "trail_stop"},
    {"isRecording", "trail_isRecording"},
    {"currentTime", "trail_currentTime"},
    {"deviceCurrentTime", "trail_deviceCurrentTime"},
    {"updateMeters", "trail_updateMeters"},
    {"peakPowerForChannel:", "trail_peakPowerForChannel:"},
    {"averagePowerForChannel:", "trail_averagePowerForChannel:"},
  };
  for (size_t i = 0; i < sizeof(selectors) / sizeof(selectors[0]); ++i) {
    Method original = class_getInstanceMethod(recorder, sel_registerName(selectors[i][0]));
    Method replacement = class_getInstanceMethod(recorder, sel_registerName(selectors[i][1]));
    if (original && replacement) method_exchangeImplementations(original, replacement);
  }
}
