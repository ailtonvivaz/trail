//! What `native` is on the Mac, on the processor: recorded H.264 is decoded, drawn and encoded
//! again one picture at a time, so memory stays flat.

pub(crate) mod asset;
pub(crate) mod camera;
pub(crate) mod framed;
pub(crate) mod movie;
mod output;
mod pictures;
pub(crate) mod plain;
#[cfg(test)]
pub(crate) mod test_support;

use std::path::PathBuf;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonVideoCodec;
use trail_screen_recording::RecordedVideoFile;
use trail_stream::ScreenStreamCodec;

/// The Mac drains an autorelease pool around its work; there is none here.
pub(crate) fn pooled<T>(work: impl FnOnce() -> T) -> T {
    work()
}

/// Whether this host reads these segments and writes `codec`: H.264 is the only video here.
pub(crate) fn check_media(codec: DaemonVideoCodec, segments: impl IntoIterator<Item = PathBuf>) -> TrailResult<()> {
    let refused = |message: &str| Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message));
    if codec == DaemonVideoCodec::Hevc {
        return refused("This computer does not encode HEVC; export the video with codec h264.");
    }
    for segment in segments {
        let video = RecordedVideoFile::open(&segment).map_err(|error| {
            TrailError::new(TrailErrorCode::Internal, "A video segment cannot be read.")
                .detail("cause", error.to_string())
        })?;
        if video.codec != ScreenStreamCodec::H264 {
            return refused(
                "This video was recorded in HEVC, which this computer does not decode; export it on a Mac.",
            );
        }
    }
    Ok(())
}

/// The error's message with what caused it.
fn explained(error: &TrailError) -> String {
    match error.details.iter().find(|detail| detail.key == "cause") {
        Some(cause) => format!("{} {}", error.message, cause.value),
        None => error.message.clone(),
    }
}
