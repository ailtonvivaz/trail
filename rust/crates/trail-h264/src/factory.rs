//! Which encoder this computer uses.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use trail_android_stream::{H264Encoder, H264EncoderConfiguration, H264EncoderFactory};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

#[cfg(windows)]
use crate::media_foundation::MediaFoundationEngine;
use crate::open_h264::OpenH264Engine;
#[cfg(target_os = "linux")]
use crate::vaapi::VaapiEngine;
use crate::worker::{LOG, ThreadedEncoder, invalid_configuration};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum H264Backend {
    /// The GPU's encoder.
    #[cfg(target_os = "linux")]
    Vaapi,
    /// Windows' own encoder.
    #[cfg(windows)]
    MediaFoundation,
    /// Cisco's encoder on the processor.
    OpenH264,
}

impl H264Backend {
    /// The one the system brings, which is tried first.
    #[cfg(target_os = "linux")]
    pub const SYSTEM: Self = Self::Vaapi;
    #[cfg(windows)]
    pub const SYSTEM: Self = Self::MediaFoundation;

    pub fn name(self) -> &'static str {
        match self {
            #[cfg(target_os = "linux")]
            Self::Vaapi => "vaapi",
            #[cfg(windows)]
            Self::MediaFoundation => "media-foundation",
            Self::OpenH264 => "openh264",
        }
    }
}

/// The system's encoder first. Once it could not open or lost a frame, this factory stays on
/// OpenH264: a stream that restarts after a failure does not meet the same one again.
#[derive(Debug, Clone, Default)]
pub struct SystemH264EncoderFactory {
    without_system: Arc<AtomicBool>,
}

impl SystemH264EncoderFactory {
    /// An encoder of exactly this kind, without a fallback.
    pub fn make_encoder_with(
        &self,
        backend: H264Backend,
        width: i64,
        height: i64,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        if configuration.target_frame_rate == 0
            || configuration.average_bit_rate == 0
            || configuration.maximum_key_frame_interval == 0
        {
            return Err(invalid_configuration());
        }
        // Two pixels is the smallest side 4:2:0 has.
        let side = |side: i64| usize::try_from(side).ok().filter(|side| (2..=16_384).contains(side));
        let (Some(width), Some(height)) = (side(width), side(height)) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This picture size cannot be encoded as H.264.",
            )
            .detail("size", format!("{width}x{height}")));
        };
        let configuration = *configuration;
        let without_system = self.without_system.clone();
        let on_failure = move || without_system.store(true, Ordering::Relaxed);
        let encoder = match backend {
            #[cfg(target_os = "linux")]
            H264Backend::Vaapi => {
                let open = move || VaapiEngine::open(width & !1, height & !1, &configuration);
                ThreadedEncoder::start(width, height, open, on_failure)?
            }
            #[cfg(windows)]
            H264Backend::MediaFoundation => {
                let open = move || MediaFoundationEngine::open(width & !1, height & !1, &configuration);
                ThreadedEncoder::start(width, height, open, on_failure)?
            }
            H264Backend::OpenH264 => {
                ThreadedEncoder::start(width, height, move || OpenH264Engine::open(&configuration), || {})?
            }
        };
        LOG.debug(
            "H.264 encoder opened",
            &[("backend", LogValue::public(backend.name())), ("size", LogValue::private(format!("{width}x{height}")))],
        );
        Ok(Box::new(encoder))
    }
}

impl H264EncoderFactory for SystemH264EncoderFactory {
    fn make_encoder(
        &self,
        width: i64,
        height: i64,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Box<dyn H264Encoder>> {
        if !self.without_system.load(Ordering::Relaxed) {
            match self.make_encoder_with(H264Backend::SYSTEM, width, height, configuration) {
                Ok(encoder) => return Ok(encoder),
                // The same arguments would be refused again.
                Err(error) if error.code == TrailErrorCode::InvalidArgument => return Err(error),
                Err(error) => {
                    LOG.notice(
                        "The system does not encode H.264 here; encoding with OpenH264",
                        &[("cause", LogValue::private(error))],
                    );
                    self.without_system.store(true, Ordering::Relaxed);
                }
            }
        }
        self.make_encoder_with(H264Backend::OpenH264, width, height, configuration)
    }
}
