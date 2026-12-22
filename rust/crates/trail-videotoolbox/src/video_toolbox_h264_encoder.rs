//! The encoder the screen streams use.

use trail_android_stream::{H264Encoder, H264EncoderConfiguration, H264EncoderFactory};
use trail_base::TrailResult;

/// VideoToolbox on a Mac. Elsewhere it reports that this host cannot encode.
#[derive(Debug, Clone, Copy, Default)]
pub struct VideoToolboxH264EncoderFactory;

#[cfg(target_os = "macos")]
impl H264EncoderFactory for VideoToolboxH264EncoderFactory {
    fn make_encoder(
        &self,
        width: i64,
        height: i64,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        let session =
            crate::h264_compression_session::VideoToolboxH264CompressionSession::new(width, height, configuration)?;
        Ok(Box::new(session))
    }
}

#[cfg(not(target_os = "macos"))]
impl H264EncoderFactory for VideoToolboxH264EncoderFactory {
    fn check_available(&self) -> TrailResult<()> {
        trail_android_stream::UnavailableH264EncoderFactory.check_available()
    }

    fn make_encoder(
        &self,
        width: i64,
        height: i64,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        trail_android_stream::UnavailableH264EncoderFactory.make_encoder(width, height, configuration)
    }
}
