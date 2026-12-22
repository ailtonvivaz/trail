//! Screen video of an Android Session from its shared screen stream hub: the hub's encoded H.264
//! packets go to a recorder (no second capture, no re-encode).

use std::sync::Arc;

use trail_base::TrailResult;
use trail_runtime::ScreenGeometry;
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
}
