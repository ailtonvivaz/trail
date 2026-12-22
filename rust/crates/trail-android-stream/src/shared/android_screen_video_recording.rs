//! Screen video of an Android Session from its shared screen stream hub: the hub's encoded H.264
//! packets go to a recorder (no second capture, no re-encode).

use std::sync::Arc;

use trail_base::{SharedClock, TrailResult};
use trail_runtime::{ScreenGeometry, ScreenVideoRequest};
use trail_screen_recording::{EncodedScreenVideoRecorder, EncodedScreenVideoStart, ScreenVideoSoundTrack};
use trail_stream::PlatformScreenStreamSubscription;

use super::android_screen_stream_hub::AndroidScreenStreamHubbing;

pub struct AndroidScreenVideoRecording;

impl AndroidScreenVideoRecording {
    /// A recording drains its subscription faster than a mirror does; the mailbox keeps a few
    /// seconds of chunks, bounded in count and bytes, while the writer starts up.
    pub const MAILBOX_CHUNKS: usize = 64;
    pub const MAILBOX_BYTES: usize = 8 * 1_024 * 1_024;

    /// The recording's own subscription to the hub, with the deeper mailbox.
    pub fn open_subscription(
        hub: &dyn AndroidScreenStreamHubbing,
        geometry: ScreenGeometry,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        hub.open_screen_stream_with_limits(geometry, Self::MAILBOX_CHUNKS, Self::MAILBOX_BYTES)
    }

    /// Starts the recorder on `subscription`. The recording is held open when its Session or
    /// stream ends, and `request.continuing` goes on with one held that way: an Android Session is
    /// replaced whenever its Runner fails, with the device still there.
    pub async fn start_recorder(
        request: ScreenVideoRequest,
        subscription: Arc<dyn PlatformScreenStreamSubscription>,
        clock: SharedClock,
        sound: Option<Arc<dyn ScreenVideoSoundTrack>>,
    ) -> TrailResult<Arc<EncodedScreenVideoRecorder>> {
        EncodedScreenVideoRecorder::start(EncodedScreenVideoStart {
            request,
            subscription,
            clock,
            sound,
            continuable: true,
            startup_timeout: EncodedScreenVideoRecorder::DEFAULT_STARTUP_TIMEOUT,
        })
        .await
    }
}
