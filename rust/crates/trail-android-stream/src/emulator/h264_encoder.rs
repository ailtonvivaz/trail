//! The H.264 encoder the Emulator mirror needs: its frames arrive as raw pixels and are encoded on
//! the host. Everything around the encoder (scaling, rotation, pacing, key-frame requests) lives in
//! the stream source.

use async_trait::async_trait;
use bytes::Bytes;
use trail_base::TrailResult;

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

/// An upright BGRA picture, tightly packed, rows top-down.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct H264Frame {
    pub bgra: Bytes,
    pub width: i64,
    pub height: i64,
    /// Position in the epoch; the presentation time is `frame_index / target_frame_rate`.
    pub frame_index: u64,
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
    /// Completes exactly once for the frame. Dropping the future abandons the frame.
    async fn encode(&self, frame: H264Frame, force_keyframe: bool) -> TrailResult<H264CompressionOutcome>;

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
