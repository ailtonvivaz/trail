//! What `native` is on the Mac, on the processor: recorded H.264 is decoded, drawn and encoded
//! again a few pictures at a time, so memory stays flat.

pub(crate) mod asset;
pub(crate) mod camera;
mod encoding;
pub(crate) mod framed;
pub(crate) mod movie;
mod output;
mod pictures;
pub(crate) mod plain;
#[cfg(test)]
pub(crate) mod test_support;

use std::path::{Path, PathBuf};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonVideoCodec;
use trail_screen_recording::RecordedVideoFile;
use trail_stream::ScreenStreamCodec;

/// The Mac drains an autorelease pool around its work; there is none here.
pub(crate) fn pooled<T>(work: impl FnOnce() -> T) -> T {
    work()
}

/// What the segment was recorded in.
fn recorded_codec(segment: &Path) -> TrailResult<DaemonVideoCodec> {
    let video = RecordedVideoFile::open(segment).map_err(|error| {
        TrailError::new(TrailErrorCode::Internal, "A video segment cannot be read.").detail("cause", error.to_string())
    })?;
    Ok(match video.codec {
        ScreenStreamCodec::H264 => DaemonVideoCodec::H264,
        ScreenStreamCodec::Hevc => DaemonVideoCodec::Hevc,
    })
}

/// Whether this host decodes these segments and encodes `codec`: H.264 is the only video here.
pub(crate) fn check_media(codec: DaemonVideoCodec, segments: impl IntoIterator<Item = PathBuf>) -> TrailResult<()> {
    let refused = |message: &str| Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message));
    for segment in segments {
        if recorded_codec(&segment)? == DaemonVideoCodec::Hevc {
            return refused(
                "This video was recorded in HEVC, which this computer does not decode. If the screen did not turn, \
                 it exports as it was recorded: without frame, its pauses kept, no captions, codec hevc. Otherwise, \
                 export it on a Mac.",
            );
        }
    }
    if codec == DaemonVideoCodec::Hevc {
        return refused("This computer does not encode HEVC; export the video with codec h264.");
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
