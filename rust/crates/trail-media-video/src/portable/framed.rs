//! Exports a single-display video in its device frame, and draws the first picture of one. A
//! picture is written when something on it changed, looked at 30 times a second: a still screen
//! costs one picture.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use trail_daemon_services::{CaptureVideoSegment, CaptureVideoSource, DaemonVideoCodec};
use trail_logging::LogValue;
use trail_media_drawing::{CaptureFrameRenderer, Picture, ScreenSource, VideoCaption};

use super::explained;
use super::output::{Output, Sound};
use super::pictures::{Pictures, Segment};
use crate::LOG;
use crate::bit_rate::average_bit_rate;
use crate::export_queue::Cancellation;

const FRAMES_PER_SECOND: u64 = 30;

fn pictures(video: &CaptureVideoSource) -> Result<Pictures, String> {
    let side = |side: i64| usize::try_from(side).unwrap_or(0);
    let segments = video.segments.iter().map(|segment| Segment {
        file: video.folder.join(&segment.file),
        start_nanoseconds: segment.start_milliseconds.saturating_mul(1_000_000),
        visible: (side(segment.width), side(segment.height)),
    });
    Pictures::of(segments.collect())
}

/// Writes `video`, drawn by `renderer`, to `file`.
pub(crate) fn export(
    video: &CaptureVideoSource,
    renderer: CaptureFrameRenderer,
    _codec: DaemonVideoCodec,
    file: &Path,
    progress: &Arc<dyn Fn(f64) + Send + Sync>,
    cancellation: &Cancellation,
) -> Result<(), String> {
    let mut pictures = pictures(video)?;
    let time_map = video.time_map.as_ref().filter(|map| !map.edits.is_empty());
    let recorded = video.duration_milliseconds.unwrap_or(0).saturating_mul(1_000_000);
    let duration = time_map.map_or(recorded, |map| map.output_duration());
    let captions: Vec<VideoCaption> = match time_map {
        Some(map) => crate::time_map_editing::captions(map, renderer.caption_parts()),
        None => renderer.caption_parts().to_vec(),
    };
    let canvas = renderer.canvas();
    let canvas = (canvas.width as usize, canvas.height as usize);
    let text = |error: trail_base::TrailError| explained(&error);
    let mut output = Output::create(file, canvas, average_bit_rate(canvas, false)).map_err(text)?;
    let mut last = None;
    let (mut decoding, mut drawing, mut encoding) = (Duration::ZERO, Duration::ZERO, Duration::ZERO);
    let mut written = 0u64;
    for frame in 0..=duration * FRAMES_PER_SECOND / 1_000_000_000 {
        if cancellation.is_cancelled() {
            return Err("cancelled".to_owned());
        }
        let at = frame * 1_000_000_000 / FRAMES_PER_SECOND;
        if at >= duration && frame > 0 {
            break;
        }
        let source = time_map.map_or(at, |map| crate::time_map_editing::source_nanoseconds(map, at));
        let index = pictures.index_at(source);
        let moment = renderer.moment(source);
        if last == Some((index, moment)) && !moment.shows_touches {
            continue;
        }
        last = Some((index, moment));
        let started = Instant::now();
        let screen = pictures.picture(index)?;
        let decoded = Instant::now();
        let drawn = renderer.picture(Some(ScreenSource::Image(&screen)), source).ok_or("a picture was not drawn")?;
        let ready = Instant::now();
        output.write(&drawn, at).map_err(text)?;
        decoding += decoded - started;
        drawing += ready - decoded;
        encoding += ready.elapsed();
        written += 1;
        progress(at as f64 / duration.max(1) as f64);
    }
    let milliseconds = |time: Duration| LogValue::public(u64::try_from(time.as_millis()).unwrap_or(u64::MAX));
    LOG.debug(
        "Framed video drawn",
        &[
            ("pictures", LogValue::public(written)),
            ("decodingMilliseconds", milliseconds(decoding)),
            ("drawingMilliseconds", milliseconds(drawing)),
            ("encodingMilliseconds", milliseconds(encoding)),
        ],
    );
    let sound = video.audio.as_ref().map(|sound| Sound {
        file: video.folder.join(&sound.file),
        start_nanoseconds: sound.start_milliseconds.saturating_mul(1_000_000),
    });
    output.finish(duration, sound, time_map, &captions).map_err(text)?;
    progress(1.0);
    Ok(())
}

/// The first picture of the video, whose first segment is `_segment`.
pub(crate) fn first_picture(video: &CaptureVideoSource, _segment: &CaptureVideoSegment) -> Result<Picture, String> {
    pictures(video)?.picture(0)
}
