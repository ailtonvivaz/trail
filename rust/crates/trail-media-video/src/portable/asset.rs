//! What a written video is.

use std::path::Path;

use trail_logging::LogValue;
use trail_screen_recording::RecordedVideoFile;

use crate::LOG;

/// The stored size of the video track.
pub(crate) fn video_size(path: &Path) -> Option<(i64, i64)> {
    RecordedVideoFile::open(path)
        .inspect_err(|error| LOG.debug("Video unreadable", &[("error", LogValue::error(error))]))
        .ok()
        .map(|video| (i64::from(video.size.0), i64::from(video.size.1)))
}
