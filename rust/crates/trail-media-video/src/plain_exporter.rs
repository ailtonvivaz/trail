//! Exports a single-display video without frame: the screen upright as the interface draws it. The
//! canvas takes the orientation the video spent most time in; a stretch in the other one is fitted
//! inside it (letterboxed) and a turn cuts straight. One frame at a time from reader to writer, so
//! memory does not grow with the video's length. A foldable exports only in 3D.
//!
//! What the screen reader said is drawn at the bottom of the picture and written as a subtitle
//! track. The screen sends a picture only when it changes, so where a caption comes or goes on a
//! still screen the last picture is written again with it.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{DaemonCaptureExport, DaemonCaptureKind, PlainVideoExport};
use trail_runtime::ScreenVideoSegment;

use crate::export_queue::{self, Cancellation};
use crate::native::{check_media, plain, pooled};
use crate::timeline_reading::VideoTimelineReading;

/// Waits for an export turn and writes the movie.
pub(crate) async fn export(mut export: PlainVideoExport) -> TrailResult<DaemonCaptureExport> {
    export.time_map = export.time_map.filter(|map| !map.edits.is_empty());
    export_queue::run(move |cancellation| pooled(|| write(export, &cancellation))).await
}

fn write(export: PlainVideoExport, cancellation: &Cancellation) -> TrailResult<DaemonCaptureExport> {
    let timeline =
        VideoTimelineReading::read(&export.directory.join(&export.video.timeline), export.rotate_by_held_orientation);
    let mut panels: Vec<&str> = export.video.segments.iter().map(|segment| segment.panel.as_str()).collect();
    panels.sort_unstable();
    panels.dedup();
    if timeline.foldable || panels.len() > 1 {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "A foldable's video exports only with its 3D device, not without frame.",
        )
        .detail("captureId", export.capture_id.as_str()));
    }
    let mut segments = export.video.segments.clone();
    segments.sort_by_key(|segment| segment.start_nanoseconds);
    let Some(source_duration) = export.video.duration_nanoseconds.filter(|_| !segments.is_empty()) else {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The video has no recorded frames to export.")
            .detail("captureId", export.capture_id.as_str()));
    };
    check_media(export.codec, segments.iter().map(|segment| export.directory.join(&segment.file)))?;
    let canvas = canvas_size(&segments, &timeline, source_duration);
    let written = plain::write(&export, &segments, &timeline, canvas, source_duration, cancellation)?;
    let byte_count = crate::byte_count(&export.file);
    crate::LOG.debug(
        "Video exported unframed",
        &[
            ("capture", trail_logging::LogValue::id(&export.capture_id)),
            ("frames", trail_logging::LogValue::public(written.frames)),
        ],
    );
    Ok(DaemonCaptureExport {
        capture_id: export.capture_id,
        kind: DaemonCaptureKind::Video,
        file: export.file,
        width: canvas.0 as i64,
        height: canvas.1 as i64,
        byte_count,
        codec: Some(export.codec),
        duration_nanoseconds: Some(written.duration_nanoseconds),
        frames: Some(written.frames),
        captions: !export.captions.is_empty(),
        export_id: None,
    })
}

/// The upright size the video spent most time in, with the even sides encoders want.
pub(crate) fn canvas_size(
    segments: &[ScreenVideoSegment],
    timeline: &VideoTimelineReading,
    duration: u64,
) -> (usize, usize) {
    let mut times: Vec<((i64, i64), u64)> = Vec::new();
    for (index, segment) in segments.iter().enumerate() {
        let end = segments.get(index + 1).map_or(duration, |next| next.start_nanoseconds);
        let mut cuts = vec![segment.start_nanoseconds];
        cuts.extend(timeline.turns.iter().map(|turn| turn.t).filter(|t| *t > segment.start_nanoseconds && *t < end));
        cuts.push(end);
        for pair in cuts.windows(2).filter(|pair| pair[1] > pair[0]) {
            let size = segment.pixel_size;
            let size = if timeline.quarter_turns(pair[0]) % 2 == 1 {
                (size.height, size.width)
            } else {
                (size.width, size.height)
            };
            match times.iter_mut().find(|(known, _)| *known == size) {
                Some((_, time)) => *time += pair[1] - pair[0],
                None => times.push((size, pair[1] - pair[0])),
            }
        }
    }
    let size = times
        .iter()
        .max_by_key(|(_, time)| *time)
        .map(|(size, _)| *size)
        .or_else(|| segments.first().map(|segment| (segment.pixel_size.width, segment.pixel_size.height)))
        .unwrap_or_default();
    ((size.0 & !1).max(0) as usize, (size.1 & !1).max(0) as usize)
}
