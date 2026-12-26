//! The captions of a stopped video: the screen reader's speech its timeline kept, through the one
//! rule in `ScreenVideoCaptions`.

use std::path::Path;

use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenVideoCaption, ScreenVideoCaptions, ScreenVideoEvent};

use crate::daemon_capture_manifest::DaemonCaptureVideo;

static LOG: Logger = Logger::new(Area::Daemon, "captures");

pub struct DaemonVideoCaptions;

impl DaemonVideoCaptions {
    /// Empty when the video has no speech, is still recording, or its timeline cannot be read.
    pub fn read(video: &DaemonCaptureVideo, directory: &Path) -> Vec<ScreenVideoCaption> {
        let Some(duration) = video.duration_nanoseconds else { return Vec::new() };
        let text = match std::fs::read_to_string(directory.join(&video.timeline)) {
            Ok(text) => text,
            Err(error) => {
                LOG.debug(
                    "Video timeline unreadable; exporting without captions",
                    &[("error.type", LogValue::error(&error))],
                );
                return Vec::new();
            }
        };
        // A line cut by a crash is the only one that can fail; the rest still count.
        let events: Vec<ScreenVideoEvent> = text
            .lines()
            .filter(|line| line.contains("\"speech\""))
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect();
        ScreenVideoCaptions::captions(&events, duration)
    }
}
