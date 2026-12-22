//! The H.264 encoder the Emulator mirror needs: its frames arrive as raw pixels and are encoded on
//! the host. Everything around the encoder (scaling, rotation, pacing, key-frame requests) lives in
//! the stream source.

use std::any::Any;

use async_trait::async_trait;
use bytes::Bytes;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::shared::AndroidUnavailableScreenStreamSource;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct H264EncoderConfiguration {
    pub target_frame_rate: u32,
    pub average_bit_rate: u32,
    pub maximum_key_frame_interval: u32,
}

impl Default for H264EncoderConfiguration {
    fn default() -> Self {
        Self { target_frame_rate: 60, average_bit_rate: 6_000_000, maximum_key_frame_interval: 600 }
    }
}

/// An upright BGRA picture the encoder lends to be filled, rows top-down. It is written once, then
/// read and encoded as many times as needed; dropping it gives its memory back to the encoder.
pub trait H264Picture: Any + Send + Sync {
    fn width(&self) -> usize;

    fn height(&self) -> usize;

    /// Lends the rows to `fill`, with the bytes from one row's start to the next's (at least four
    /// per pixel). Refused once the picture went to the encoder, which may still be reading it.
    fn write(&mut self, fill: &mut dyn FnMut(&mut [u8], usize)) -> TrailResult<()>;

    /// Lends the rows and their stride to `look`.
    fn read(&self, look: &mut dyn FnMut(&[u8], usize)) -> TrailResult<()>;
}

/// The failure of preparing a picture, from whoever was preparing it.
pub fn h264_picture_failure(reason: &str, status: i32) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android Emulator frame could not be prepared for encoding.",
    )
    .retryable(true)
    .detail("operation", "android-emulator-frame-convert")
    .detail("reason", reason)
    .detail("status", status.to_string())
}

/// An access unit in AVCC framing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct H264CompressionOutput {
    pub is_keyframe: bool,
    /// The `avcC` record, when this output starts a decoder generation or changes it.
    pub decoder_configuration: Option<Bytes>,
    pub payload: Bytes,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum H264CompressionOutcome {
    Encoded(H264CompressionOutput),
    Dropped,
}

/// One configured encoder: a size and a configuration that do not change while it lives.
#[async_trait]
pub trait H264Encoder: Send + Sync {
    /// A picture of the encoder's size, to fill and hand to [`H264Encoder::encode`].
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>>;

    /// Completes exactly once for the frame. Dropping the future abandons the frame. The
    /// presentation time is `frame_index / target_frame_rate`, so it grows with every call.
    async fn encode(
        &self,
        picture: &dyn H264Picture,
        frame_index: u64,
        force_keyframe: bool,
    ) -> TrailResult<H264CompressionOutcome>;

    fn change_bit_rate(&self, average_bit_rate: u32) -> TrailResult<()>;

    /// Releases the encoder; pending frames fail. Repeated calls are idempotent.
    fn close(&self);
}

pub trait H264EncoderFactory: Send + Sync {
    /// Fails with what a stream request reports when this host cannot encode.
    fn check_available(&self) -> TrailResult<()> {
        Ok(())
    }

    fn make_encoder(
        &self,
        width: i64,
        height: i64,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>>;
}

/// The factory of a host with no encoder: the mirror of an Emulator is refused.
#[derive(Debug, Clone, Copy, Default)]
pub struct UnavailableH264EncoderFactory;

impl H264EncoderFactory for UnavailableH264EncoderFactory {
    fn check_available(&self) -> TrailResult<()> {
        Err(AndroidUnavailableScreenStreamSource::error())
    }

    fn make_encoder(
        &self,
        _width: i64,
        _height: i64,
        _configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        Err(AndroidUnavailableScreenStreamSource::error())
    }
}
