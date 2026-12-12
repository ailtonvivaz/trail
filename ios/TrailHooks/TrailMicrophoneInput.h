#import <AVFoundation/AVFoundation.h>

BOOL trail_microphone_enabled(void);
void trail_microphone_recorder_install(void);

@interface TrailMicrophoneInput : NSObject
- (BOOL)fill:(AVAudioPCMBuffer *)buffer;
- (void)pause;
- (void)stop;
@end
