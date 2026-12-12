#import "TrailMicrophoneInput.h"
#import "TrailHooksGate.h"
#include <fcntl.h>
#include <unistd.h>

static NSDictionary *trail_input_config(void) {
  const char *path = getenv("TRAIL_MICROPHONE_CONFIG");
  if (!path || !trail_gate_active()) return nil;
  NSData *data = [NSData dataWithContentsOfFile:@(path)];
  if (!data) return nil;
  NSDictionary *config = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![config isKindOfClass:NSDictionary.class] ||
      ![NSBundle.mainBundle.bundleIdentifier isEqual:config[@"applicationId"]]) return nil;
  return config;
}

BOOL trail_microphone_enabled(void) {
  return trail_input_config() != nil;
}

// The recorder's serial queue consumes a selection once. Atomic marker files let the
// producer observe even a recording shorter than one filesystem notification interval.
@implementation TrailMicrophoneInput {
  NSString *_directory;
  NSData *_samples;
  BOOL _loop;
  BOOL _active;
  int _pipe;
  double _position;
  double _duration;
  double _nextLevel;
  float _peak;
}

- (instancetype)init {
  if ((self = [super init])) _pipe = -1;
  return self;
}

- (void)pause {
  // No live reader while paused. The producer discards samples until the next fill.
  if (_pipe < 0) return;
  close(_pipe);
  _pipe = -1;
  if (![[NSData data] writeToFile:[_directory stringByAppendingPathComponent:@"paused"] atomically:YES]) {
    [self stop];
  }
}

- (void)stop {
  if (_pipe >= 0) close(_pipe);
  _pipe = -1;
  _samples = nil;
  if (!_active) return;
  _active = NO;
  [@(_duration).stringValue writeToFile:[_directory stringByAppendingPathComponent:@"finished"]
                            atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)dealloc {
  [self stop];
}

- (void)select:(NSDictionary *)config {
  [self stop];
  _position = _duration = 0;
  _peak = 0;
  _nextLevel = 0.1;
  _directory = [config[@"directory"] copy];
  if (!_directory || [config[@"source"] isEqual:@"silence"]) return;
  NSString *path = [_directory stringByAppendingPathComponent:@"input"];
  if ([config[@"source"] isEqual:@"host"]) {
    _pipe = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (_pipe < 0) return;
  } else {
    _samples = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (_samples.length < 2) return;
  }
  _loop = [config[@"loop"] boolValue];
  NSData *pid = [@(getpid()).stringValue dataUsingEncoding:NSUTF8StringEncoding];
  // Link a fully written marker so the producer can read the PID immediately,
  // even when two recorders compete for the same selection.
  NSString *temp = [_directory stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  NSString *started = [_directory stringByAppendingPathComponent:@"started"];
  if ([pid writeToFile:temp options:NSDataWritingWithoutOverwriting error:nil]) {
    _active = link(temp.fileSystemRepresentation, started.fileSystemRepresentation) == 0;
    unlink(temp.fileSystemRepresentation);
  }
  if (!_active) [self stop];
}

- (BOOL)fill:(AVAudioPCMBuffer *)buffer {
  NSDictionary *config = trail_input_config();
  if (![_directory isEqual:config[@"directory"]]) [self select:config];
  // The producer can revoke a selection while this process still maps its samples.
  if (_active && access(_directory.fileSystemRepresentation, F_OK) != 0) [self stop];
  if (_active && !_samples && _pipe < 0) {
    NSString *path = [_directory stringByAppendingPathComponent:@"input"];
    _pipe = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    NSString *paused = [_directory stringByAppendingPathComponent:@"paused"];
    if (_pipe < 0 || unlink(paused.fileSystemRepresentation) != 0) [self stop];
  }
  double rate = buffer.format.sampleRate;
  if (!buffer.floatChannelData || rate <= 0) return NO;
  AVAudioFrameCount count = buffer.frameLength;
  double step = 48000.0 / rate;
  NSMutableData *chunk = nil;
  if (_active && _pipe >= 0) {
    NSUInteger frames = (NSUInteger)floor(_position + count * step);
    chunk = [NSMutableData dataWithLength:(frames + 1) * sizeof(int16_t)];
    ssize_t bytes = read(_pipe, chunk.mutableBytes, frames * sizeof(int16_t));
    if (bytes < 0 && errno != EAGAIN && errno != EINTR) [self stop];
  }
  NSData *data = chunk ?: _samples;
  const int16_t *samples = data.bytes;
  NSUInteger length = data.length / sizeof(int16_t);
  for (AVAudioFrameCount i = 0; i < count; ++i) {
    float value = 0;
    if (_active && _position < length) {
      value = samples[(NSUInteger)_position] / 32768.0f;
      _peak = fmaxf(_peak, fabsf(value));
      _position += step;
      _duration += 1.0 / rate;
      if (!chunk && _position >= length) {
        if (_loop) _position = fmod(_position, length);
        else [self stop];
      }
    }
    for (unsigned c = 0; c < buffer.format.channelCount; ++c) {
      buffer.floatChannelData[c][i] = value;
    }
  }
  if (chunk) _position -= floor(_position);
  if (_active && _duration >= _nextLevel) {
    [@(_peak).stringValue writeToFile:[_directory stringByAppendingPathComponent:@"level"]
                          atomically:YES encoding:NSUTF8StringEncoding error:nil];
    _nextLevel = _duration + 0.1;
    _peak = 0;
  }
  return YES;
}
@end
