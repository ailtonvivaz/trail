#import "TrailMicrophoneInput.h"
#import "TrailHooksGate.h"
#include <fcntl.h>
#include <sys/stat.h>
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

BOOL trail_microphone_current(NSString *directory) {
  return [directory isEqual:trail_input_config()[@"directory"]] &&
         access(directory.fileSystemRepresentation, F_OK) == 0;
}

// A single input tap buffer can be larger than the FIFO. Drain it as packets
// arrive and keep at most half a second of mono PCM for the next callback.
@interface TrailLiveInput : NSObject
- (instancetype)initWithPath:(NSString *)path;
- (NSData *)takeFrames:(NSUInteger)count;
@end

@implementation TrailLiveInput {
  dispatch_queue_t _queue;
  dispatch_source_t _source;
  NSMutableData *_pending;
  dispatch_semaphore_t _closed;
}

- (instancetype)initWithPath:(NSString *)path {
  if (!(self = [super init])) return nil;
  // The host closes its writer between packets. Keep the write side open here
  // so a temporary lack of writers doesn't trigger repeated EOF notifications.
  int fd = open(path.fileSystemRepresentation, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return nil;
  struct stat info;
  if (fstat(fd, &info) != 0 || !S_ISFIFO(info.st_mode)) {
    close(fd);
    return nil;
  }
  _queue = dispatch_queue_create("app.trail.microphone.pcm", DISPATCH_QUEUE_SERIAL);
  _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, _queue);
  if (!_source) {
    close(fd);
    return nil;
  }
  NSMutableData *pending = _pending = [NSMutableData data];
  dispatch_semaphore_t closed = _closed = dispatch_semaphore_create(0);
  dispatch_source_set_event_handler(_source, ^{
    int16_t packet[4096];
    ssize_t size = read(fd, packet, sizeof(packet));
    if (size <= 0) return;
    [pending appendBytes:packet length:(NSUInteger)size];
    const NSUInteger limit = 24000 * sizeof(int16_t);
    if (pending.length > limit) {
      [pending replaceBytesInRange:NSMakeRange(0, pending.length - limit) withBytes:NULL length:0];
    }
  });
  dispatch_source_set_cancel_handler(_source, ^{
    close(fd);
    dispatch_semaphore_signal(closed);
  });
  dispatch_resume(_source);
  return self;
}

- (NSData *)takeFrames:(NSUInteger)count {
  NSMutableData *chunk = [NSMutableData dataWithLength:(count + 1) * sizeof(int16_t)];
  dispatch_sync(_queue, ^{
    NSUInteger bytes = MIN(count, self->_pending.length / sizeof(int16_t)) * sizeof(int16_t);
    if (!bytes) return;
    [self->_pending getBytes:chunk.mutableBytes length:bytes];
    [self->_pending replaceBytesInRange:NSMakeRange(0, bytes) withBytes:NULL length:0];
  });
  return chunk;
}

- (void)dealloc {
  if (!_source) return;
  // Only the recorder or tap worker releases the reader. Finish closing before
  // a rapid resume can reuse the same FIFO.
  dispatch_source_cancel(_source);
  dispatch_semaphore_wait(_closed, DISPATCH_TIME_FOREVER);
}
@end

// A capture consumes a selection once. Atomic marker files let the
// producer observe even a recording shorter than one filesystem notification interval.
@implementation TrailMicrophoneInput {
  NSString *_directory;
  NSData *_samples;
  BOOL _loop;
  BOOL _active;
  TrailLiveInput *_live;
  double _position;
  double _duration;
  double _nextLevel;
  float _peak;
}

- (NSString *)liveDirectory {
  return _active && _live ? _directory : nil;
}

- (void)pause {
  // No live reader while paused. The producer discards samples until the next fill.
  if (!_live) return;
  _live = nil;
  _peak = 0;
  unlink([_directory stringByAppendingPathComponent:@"level"].fileSystemRepresentation);
  if (![[NSData data] writeToFile:[_directory stringByAppendingPathComponent:@"paused"] atomically:YES]) {
    [self stop];
  }
}

- (void)stop {
  BOOL wasLive = _active && !_samples;
  _live = nil;
  _samples = nil;
  if (!_active) return;
  _active = NO;
  [@(_duration).stringValue writeToFile:[_directory stringByAppendingPathComponent:@"finished"]
                            atomically:YES encoding:NSUTF8StringEncoding error:nil];
  if (wasLive) _directory = nil;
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
  NSString *started = [_directory stringByAppendingPathComponent:@"started"];
  if ([config[@"source"] isEqual:@"host"]) {
    // A fast restart can arrive while the producer is retiring the old pipe.
    // Retry on the next buffer without ever reading the previous session.
    if (access(started.fileSystemRepresentation, F_OK) == 0) {
      _directory = nil;
      return;
    }
    _live = [[TrailLiveInput alloc] initWithPath:path];
    if (!_live) return;
  } else {
    _samples = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (_samples.length < 2) return;
  }
  _loop = [config[@"loop"] boolValue];
  NSData *pid = [@(getpid()).stringValue dataUsingEncoding:NSUTF8StringEncoding];
  // Link a fully written marker so the producer can read the PID immediately,
  // even when two recorders compete for the same selection.
  NSString *temp = [_directory stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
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
  if (_active && !_samples && !_live) {
    NSString *path = [_directory stringByAppendingPathComponent:@"input"];
    _live = [[TrailLiveInput alloc] initWithPath:path];
    NSString *paused = [_directory stringByAppendingPathComponent:@"paused"];
    if (!_live || unlink(paused.fileSystemRepresentation) != 0) [self stop];
  }
  double rate = buffer.format.sampleRate;
  if (!buffer.floatChannelData || rate <= 0) return NO;
  AVAudioFrameCount count = buffer.frameLength;
  double step = 48000.0 / rate;
  NSData *chunk = [_live takeFrames:(NSUInteger)floor(_position + count * step)];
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
