#import <AVFoundation/AVFoundation.h>

BOOL trail_microphone_enabled(void);
BOOL trail_microphone_current(NSString *directory);
void trail_microphone_recorder_install(void);
void trail_microphone_engine_install(void);

@interface TrailMicrophoneInput : NSObject
@property(nonatomic, readonly) NSString *liveDirectory;
- (BOOL)fill:(AVAudioPCMBuffer *)buffer;
- (void)pause;
- (void)stop;
@end
