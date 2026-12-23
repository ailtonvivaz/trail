//! Recorded video with the Mac's media frameworks: a Capture's preview and exports, the unframed
//! export, and the video the Android Camera plays.

mod bit_rate;
#[cfg(target_os = "macos")]
mod camera_video;
mod caption_timeline;
mod capture_codec;
mod export_queue;
mod fold;
#[cfg_attr(not(target_os = "macos"), path = "portable/mod.rs")]
mod native;
mod plain_exporter;
mod time_map_editing;
mod timeline_reading;

#[cfg(test)]
mod tests;

pub use bit_rate::average_bit_rate;
#[cfg(target_os = "macos")]
pub use camera_video::AndroidCameraVideoComposer;
pub use capture_codec::HostCaptureCodec;
pub use export_queue::{Cancellation, VideoExportSlots, on_own_thread, run, run_in};
pub use fold::FoldPictureDrawing;
pub use time_map_editing::{captions, output_nanoseconds, source_nanoseconds};
pub use timeline_reading::{VideoTimelineReading, VideoTurn};

use std::path::Path;

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Media, "render");

/// The size of a written export; 0 when it cannot be read.
fn byte_count(file: &Path) -> u64 {
    std::fs::metadata(file)
        .inspect_err(|error| LOG.debug("Export size unreadable", &[("error", LogValue::error(error))]))
        .map_or(0, |metadata| metadata.len())
}
