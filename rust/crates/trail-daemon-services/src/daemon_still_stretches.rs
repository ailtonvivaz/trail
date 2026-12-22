//! A video's still stretches for its exports and its live preview. A recording finds them as it
//! records (`ScreenVideoStillness`); a video recorded without them is read from its files once,
//! one at a time, and the result kept in its manifest.

use std::ops::Range;
use std::path::Path;
use std::sync::Arc;

use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenVideoSound, ScreenVideoStretch, StillStretchHandling, StillStretches, VideoTimeMap};

use crate::daemon_capture_manifest::DaemonCaptureVideo;
use crate::daemon_capture_media::{CaptureMediaCodec, CaptureStillnessSegment};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

pub struct DaemonStillStretches;

impl DaemonStillStretches {
    /// The time map an export of `video` plays through, `handling` its still stretches. `None`
    /// when the video plays as recorded. Built from whole milliseconds, as clients receive the
    /// video, so a live preview cuts at the very instants the export does.
    pub fn time_map(
        video: &DaemonCaptureVideo,
        stretches: Option<&[ScreenVideoStretch]>,
        handling: StillStretchHandling,
    ) -> Option<VideoTimeMap> {
        let duration = video.duration_nanoseconds?;
        let millisecond = |nanoseconds: u64| nanoseconds / 1_000_000 * 1_000_000;
        let ranges: Vec<Range<u64>> = stretches?
            .iter()
            .map(|stretch| {
                let start = millisecond(stretch.start_nanoseconds);
                start..start.saturating_add(millisecond(stretch.duration_nanoseconds))
            })
            .collect();
        let map = VideoTimeMap::for_still_stretches(millisecond(duration), &ranges, handling);
        (!map.edits.is_empty()).then_some(map)
    }

    /// `stretches` less the stretches the device was lost: those hold the last picture, they were
    /// not seen still, and an edit never removes them.
    pub fn excluding_interruptions(
        stretches: Option<Vec<ScreenVideoStretch>>,
        video: &DaemonCaptureVideo,
    ) -> Option<Vec<ScreenVideoStretch>> {
        let stretches = stretches?;
        let Some(interruptions) = video.interruptions.as_ref().filter(|lost| !lost.is_empty()) else {
            return Some(stretches);
        };
        let end = video.duration_nanoseconds.unwrap_or(u64::MAX);
        let lost: Vec<Range<u64>> = interruptions
            .iter()
            .map(|interruption| {
                let start = interruption.start_nanoseconds;
                let until = interruption.duration_nanoseconds.map_or(end, |span| start.saturating_add(span));
                start..start.max(until)
            })
            .collect();
        let ranges: Vec<Range<u64>> = stretches.iter().map(ScreenVideoStretch::range).collect();
        Some(StillStretches::excluding(&lost, &ranges).into_iter().map(ScreenVideoStretch::from).collect())
    }

    /// Reads the still stretches of a stopped video from its files. `None` when the video cannot
    /// be read (logged): it then plays as recorded.
    pub async fn read(
        codec: Arc<dyn CaptureMediaCodec>,
        video: &DaemonCaptureVideo,
        directory: &Path,
        capture_id: &str,
    ) -> Option<Vec<ScreenVideoStretch>> {
        let duration = video.duration_nanoseconds.filter(|_| !video.segments.is_empty())?;
        let segments = video
            .segments
            .iter()
            .map(|segment| CaptureStillnessSegment {
                file: directory.join(&segment.file),
                panel: segment.panel.clone(),
                start_nanoseconds: segment.start_nanoseconds,
            })
            .collect();
        let sound = match &video.sound {
            ScreenVideoSound::Recorded(track) => Some((directory.join(&track.file), track.start_nanoseconds)),
            _ => None,
        };
        match codec.still_stretches(segments, sound, video.sound.clone(), duration).await {
            Ok(found) => Self::excluding_interruptions(Some(found), video),
            Err(error) => {
                LOG.debug(
                    "Still stretches not read; the video plays as recorded",
                    &[("capture", LogValue::id(capture_id)), ("error.type", LogValue::error(&error))],
                );
                None
            }
        }
    }
}
