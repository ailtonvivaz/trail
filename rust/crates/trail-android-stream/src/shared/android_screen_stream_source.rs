//! The seam between a producer of Android video (the Emulator's frames, scrcpy) and the hub that
//! hands it to consumers.

use std::sync::Arc;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::future::BoxFuture;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, SessionTeardownReport};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamFormat, ScreenStreamProducerStatistics};

/// One H.264 access unit emitted by the Android producer before runtime epoch/sequence assignment.
#[derive(Debug, Clone, PartialEq)]
pub struct AndroidScreenStreamPacket {
    pub kind: ScreenStreamChunkKind,
    pub format: ScreenStreamFormat,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub payload: Bytes,
}

/// A bounded visual sample emitted independently from the encoded delivery path.
#[derive(Debug, Clone, PartialEq)]
pub struct AndroidScreenStreamVisualFrame {
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub luma: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AndroidScreenStreamSourceEvent {
    Packet(AndroidScreenStreamPacket),
    Visual(AndroidScreenStreamVisualFrame),
    Statistics(Box<ScreenStreamProducerStatistics>),
}

pub type AndroidScreenStreamEventHandler = Arc<dyn Fn(AndroidScreenStreamSourceEvent) + Send + Sync>;
pub type AndroidScreenStreamTerminalHandler = Arc<dyn Fn(TrailError) + Send + Sync>;

/// Reads the device's current geometry.
pub type AndroidGeometryResolver = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<ScreenGeometry>> + Send + Sync>;

/// Narrow producer seam implemented by the Emulator's gRPC frame source and by scrcpy.
///
/// The source owns capture/encoding details. The hub owns Trail epochs, subscriber isolation,
/// bounded buffering, decoder resynchronization, and visual-observation ownership.
/// Event and terminal callbacks are serialized in source order and are never invoked concurrently.
#[async_trait]
pub trait AndroidScreenStreamSourcing: Send + Sync {
    fn start(
        &self,
        declared_geometry: ScreenGeometry,
        on_event: AndroidScreenStreamEventHandler,
        on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()>;

    /// Requests SPS/PPS followed by an IDR. Implementations must coalesce concurrent requests.
    fn request_keyframe(&self);

    /// Requests or schedules a fresh visual sample without queueing every source frame.
    fn request_visual_sample(&self);

    /// Stops every producer-owned process, socket and temporary artifact, then proves their
    /// absence. Repeated calls must await the same idempotent teardown.
    async fn stop(&self) -> SessionTeardownReport;

    /// Re-runs cleanup and absence probes after an inconclusive stop. It never starts, resets, or
    /// adopts a producer and must remain scoped to the resources captured by this source instance.
    async fn recover_absence(&self, guest_serial: Option<String>) -> SessionTeardownReport;

    /// The producer's control channel once its socket is connected and the size of the video it
    /// encodes is known, waiting at most the producer's startup deadline. Only a started source
    /// has one; the Emulator's gRPC source has none (its input goes through gRPC).
    async fn control_target(&self) -> TrailResult<AndroidStreamControlTarget> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This Android screen stream producer has no control channel.",
        )
        .detail("capability", "streamControl"))
    }
}

/// Writes whole wire messages, in order.
pub type AndroidStreamControlSender = Arc<dyn Fn(Vec<Bytes>) -> BoxFuture<'static, TrailResult<()>> + Send + Sync>;

/// Where a producer with a control socket (scrcpy, a physical device) injects input: positional
/// events are in `video_pixel_size`, the frame the producer encodes now (scrcpy drops any other
/// size). Each element of `send` is one whole wire message, written in order.
#[derive(Clone)]
pub struct AndroidStreamControlTarget {
    pub video_pixel_size: ScreenPixelSize,
    /// The control connection, unique in the process: state the device keeps per connection (a
    /// scrcpy UHID keyboard is destroyed with its socket) is tied to it.
    pub channel: u64,
    pub send: AndroidStreamControlSender,
}

impl std::fmt::Debug for AndroidStreamControlTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AndroidStreamControlTarget")
            .field("video_pixel_size", &self.video_pixel_size)
            .field("channel", &self.channel)
            .finish_non_exhaustive()
    }
}

/// The mirror on a host that cannot encode: the Emulator's frames are encoded on the Mac's
/// hardware, so elsewhere the Android adapter runs without a mirror and says so.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidUnavailableScreenStreamSource;

impl AndroidUnavailableScreenStreamSource {
    pub fn error() -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android mirror is encoded with VideoToolbox and needs macOS.",
        )
        .detail("capability", "screenStream")
    }
}

#[async_trait]
impl AndroidScreenStreamSourcing for AndroidUnavailableScreenStreamSource {
    fn start(
        &self,
        _declared_geometry: ScreenGeometry,
        _on_event: AndroidScreenStreamEventHandler,
        _on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()> {
        Err(Self::error())
    }

    fn request_keyframe(&self) {}

    fn request_visual_sample(&self) {}

    async fn stop(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}
