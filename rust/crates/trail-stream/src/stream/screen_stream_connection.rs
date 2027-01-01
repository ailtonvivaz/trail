//! What a platform provides to stream a device's screen.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_runtime::DeviceSessionConnection;

use super::screen_stream_models::{ScreenStreamCodec, ScreenStreamEvent, ScreenStreamTerminal};

#[async_trait]
pub trait PlatformScreenStreamSubscription: Send + Sync {
    /// Returns `None` only after an orderly close/cancellation. Failed terminals declare whether
    /// the shared producer generation or only this subscriber became invalid. Implementations must
    /// resume a pending call when cancelled and must never retain an unbounded event queue.
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>;

    /// Coalesces repeated requests and forces a decoder synchronization point when supported.
    fn request_keyframe(&self);

    /// The most pictures per second this subscriber needs; `None` is every picture. A producer
    /// with one fixed rate ignores it.
    fn set_rate(&self, _maximum_per_second: Option<u8>) {}

    /// Synchronously signals cancellation. Repeated calls are idempotent.
    fn cancel(&self);

    /// The codec every chunk of this subscription carries, known before the first one: the
    /// daemon announces it in `stream.opened`.
    fn codec(&self) -> ScreenStreamCodec {
        ScreenStreamCodec::H264
    }
}

#[async_trait]
pub trait ScreenStreamOutputConnection: DeviceSessionConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>>;
}
