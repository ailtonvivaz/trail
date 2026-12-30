//! One subscriber's view of a device's screen stream.

use std::fmt;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};

use futures_util::future::{BoxFuture, FutureExt};
use trail_base::{Buffering, DeviceId, EventStream, event_stream};
use trail_runtime::ScreenTouchEvent;

use super::screen_stream_models::{ScreenStreamCodec, ScreenStreamEvent, ScreenStreamTerminal};

type NextOperation =
    Box<dyn Fn() -> BoxFuture<'static, Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>> + Send + Sync>;
type KeyframeOperation = Box<dyn Fn() + Send + Sync>;
type RateOperation = Box<dyn Fn(Option<u8>) + Send + Sync>;
type CloseOperation = Box<dyn Fn() -> BoxFuture<'static, ()> + Send + Sync>;

/// A screen stream held by one subscriber. It must be closed: `close` is what releases the
/// producer.
pub struct ScreenStream {
    pub stream_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    /// The codec every chunk carries (`PlatformScreenStreamSubscription::codec`).
    pub codec: ScreenStreamCodec,
    touches: Mutex<Option<EventStream<ScreenTouchEvent>>>,
    closed: AtomicBool,
    next_operation: NextOperation,
    keyframe_operation: KeyframeOperation,
    rate_operation: RateOperation,
    close_operation: CloseOperation,
}

impl ScreenStream {
    /// `codec` starts as H.264, `touches` as a stream that already ended and the rate as fixed;
    /// `with_codec`, `with_touches` and `with_rate` replace them.
    pub fn new<N, NF, K, C, CF>(
        stream_id: impl Into<String>,
        device_id: DeviceId,
        session_id: impl Into<String>,
        generation: u64,
        next: N,
        request_keyframe: K,
        close: C,
    ) -> Self
    where
        N: Fn() -> NF + Send + Sync + 'static,
        NF: Future<Output = Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>> + Send + 'static,
        K: Fn() + Send + Sync + 'static,
        C: Fn() -> CF + Send + Sync + 'static,
        CF: Future<Output = ()> + Send + 'static,
    {
        let (_, finished) = event_stream(Buffering::Unbounded);
        Self {
            stream_id: stream_id.into(),
            device_id,
            session_id: session_id.into(),
            generation,
            codec: ScreenStreamCodec::H264,
            touches: Mutex::new(Some(finished)),
            closed: AtomicBool::new(false),
            next_operation: Box::new(move || next().boxed()),
            keyframe_operation: Box::new(request_keyframe),
            rate_operation: Box::new(|_| {}),
            close_operation: Box::new(move || close().boxed()),
        }
    }

    pub fn with_codec(mut self, codec: ScreenStreamCodec) -> Self {
        self.codec = codec;
        self
    }

    pub fn with_touches(mut self, touches: EventStream<ScreenTouchEvent>) -> Self {
        self.touches = Mutex::new(Some(touches));
        self
    }

    pub fn with_rate(mut self, set_rate: impl Fn(Option<u8>) + Send + Sync + 'static) -> Self {
        self.rate_operation = Box::new(set_rate);
        self
    }

    /// Touches dispatched on the device by anyone but this stream's own lease, live, oldest
    /// dropped first when the reader lags (`ScreenTouchHub`). Ends when the stream closes. One
    /// reader: `None` after the first call.
    pub fn take_touches(&self) -> Option<EventStream<ScreenTouchEvent>> {
        self.touches.lock().unwrap_or_else(PoisonError::into_inner).take()
    }

    pub async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        if self.closed.load(Ordering::Acquire) {
            return Ok(None);
        }
        (self.next_operation)().await
    }

    pub fn request_keyframe(&self) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        (self.keyframe_operation)();
    }

    /// The most pictures per second this subscriber needs (`PlatformScreenStreamSubscription::set_rate`).
    pub fn set_rate(&self, maximum_per_second: Option<u8>) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        (self.rate_operation)(maximum_per_second);
    }

    /// Closes once; later calls return at once. The producer is released even if the caller is
    /// cancelled while waiting.
    pub async fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        trail_base::run_to_completion((self.close_operation)()).await;
    }
}

impl fmt::Debug for ScreenStream {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ScreenStream").field("stream_id", &self.stream_id).finish_non_exhaustive()
    }
}

impl Drop for ScreenStream {
    fn drop(&mut self) {
        debug_assert!(
            std::thread::panicking() || self.closed.load(Ordering::Acquire),
            "ScreenStream leaked without an explicit close(): {}",
            self.stream_id
        );
    }
}
