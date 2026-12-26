//! The reading and writing of an unframed export. One that asks for nothing the recording does not
//! have is the recording itself, with no loss. Captions are drawn on the pictures and go in a subtitle
//! track; over pictures this computer does not decode, only in the track.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{DaemonVideoCodec, PlainVideoExport};
use trail_media_drawing::{Bitmap, CGPoint, CGRect, CGSize, Picture, VideoCaption, VideoCaptionStrips, rotated};
use trail_runtime::{ScreenVideoSegment, ScreenVideoSound};

use super::output::{Output, Sound, copy_with};
use super::pictures::{Pictures, Segment};
use super::{check_media, recorded_codec};
use crate::export_queue::Cancellation;
use crate::timeline_reading::VideoTimelineReading;

pub(crate) struct Written {
    pub size: (usize, usize),
    pub frames: u64,
    pub duration_nanoseconds: u64,
}

fn internal(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, message)
}

pub(crate) fn write(
    export: &PlainVideoExport,
    segments: &[ScreenVideoSegment],
    timeline: &VideoTimelineReading,
    canvas: (usize, usize),
    source_duration: u64,
    cancellation: &Cancellation,
) -> TrailResult<Written> {
    let side = |side: i64| usize::try_from(side).unwrap_or(0);
    let sound = match &export.video.sound {
        ScreenVideoSound::Recorded(track) => {
            Some(Sound { file: export.directory.join(&track.file), start_nanoseconds: track.start_nanoseconds })
        }
        _ => None,
    };
    let map = export.time_map.as_ref();
    if let [segment] = segments
        && map.is_none()
        && timeline.turns.iter().all(|turn| turn.quarter_turns == 0)
        && (export.captions.is_empty() || export.codec == DaemonVideoCodec::Hevc)
        && recorded_codec(&export.directory.join(&segment.file))? == export.codec
    {
        let recorded = export.directory.join(&segment.file);
        let size = (side(segment.pixel_size.width), side(segment.pixel_size.height));
        let captions: Vec<VideoCaption> = export.captions.iter().map(VideoCaption::from).collect();
        // The same parts a long caption is drawn in.
        let strips = VideoCaptionStrips::new(&captions, CGSize { width: size.0 as f64, height: size.1 as f64 });
        let captions = strips.as_ref().map_or(&[][..], VideoCaptionStrips::captions);
        copy_with(&recorded, sound.as_ref(), captions, source_duration, size, &export.file).map_err(|error| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "The recorded video could not be copied.")
                .retryable(true)
                .detail("cause", error.to_string())
        })?;
        return Ok(Written { size, frames: segment.frames, duration_nanoseconds: source_duration });
    }
    check_media(export.codec, segments.iter().map(|segment| export.directory.join(&segment.file)))?;

    let canvas = super::output::video_size(canvas);
    let duration = map.map_or(source_duration, |map| map.output_duration());
    let mut captions: Vec<VideoCaption> = export.captions.iter().map(VideoCaption::from).collect();
    if let Some(map) = map {
        captions = crate::time_map_editing::captions(map, &captions);
    }
    let strips = VideoCaptionStrips::new(&captions, CGSize { width: canvas.0 as f64, height: canvas.1 as f64 });
    let segments = segments.iter().map(|segment| Segment {
        file: export.directory.join(&segment.file),
        start_nanoseconds: segment.start_nanoseconds,
        visible: (side(segment.pixel_size.width), side(segment.pixel_size.height)),
    });
    let mut pictures = Pictures::of(segments.collect()).map_err(internal)?;
    let changes = strips.as_ref().map(VideoCaptionStrips::changes).unwrap_or_default();
    let events = events(&pictures, map, &changes, duration);
    let turns: Vec<i64> = pictures.shown().iter().map(|picture| timeline.quarter_turns(picture.at)).collect();

    // About 8 Mbps for a phone screen; the screen's flat areas need far less.
    let mut output = Output::create(&export.file, canvas, (canvas.0 * canvas.1 * 3).max(2_000_000))?;
    pictures.decoding(events.iter().map(|(_, index)| *index).collect(), |mut decoded| {
        for &(at, index) in &events {
            if cancellation.is_cancelled() {
                return Err(internal("The export was cancelled."));
            }
            let screen = decoded.picture(index).map_err(internal)?;
            let drawn = drawn(&screen, turns[index], canvas, strips.as_ref(), at as f64 / 1e9)
                .ok_or_else(|| internal("A video frame could not be drawn."))?;
            output.write_whole(&drawn, at)?;
            (export.progress)(at as f64 / duration.max(1) as f64);
        }
        Ok(())
    })?;
    let captions = strips.as_ref().map_or(&[][..], VideoCaptionStrips::captions);
    output.finish(duration, sound, map, captions)?;
    Ok(Written { size: canvas, frames: events.len() as u64, duration_nanoseconds: duration })
}

/// When a picture is written, and which: each recorded one that plays, and the one on screen again
/// where a caption comes, changes or goes.
fn events(
    pictures: &Pictures,
    map: Option<&trail_runtime::VideoTimeMap>,
    changes: &[f64],
    duration: u64,
) -> Vec<(u64, usize)> {
    let mut events: Vec<(u64, usize)> = Vec::new();
    for (index, picture) in pictures.shown().iter().enumerate() {
        let at = match map {
            // One inside a removed stretch is left out: the stretch is still.
            Some(map) => match map.output_time(picture.at.min(map.duration)) {
                Some(at) => at,
                None => continue,
            },
            None => picture.at,
        };
        if at < duration && events.last().is_none_or(|(last, _)| *last < at) {
            events.push((at, index));
        }
    }
    for change in changes {
        // Rounded up, so the picture shows what comes after the change, never what came before.
        let at = (change * 1_000.0).ceil().max(0.0) as u64 * 1_000_000;
        let place = events.partition_point(|(other, _)| *other < at);
        if at >= duration || events.get(place).is_some_and(|(other, _)| *other == at) {
            continue;
        }
        if let Some(&(_, index)) = place.checked_sub(1).and_then(|before| events.get(before)) {
            events.insert(place, (at, index));
        }
    }
    events
}

/// `screen` turned `turns` quarter turns clockwise, whole and centered in `canvas`, with what is
/// said at `seconds` over it.
fn drawn(
    screen: &Picture,
    turns: i64,
    canvas: (usize, usize),
    strips: Option<&VideoCaptionStrips>,
    seconds: f64,
) -> Option<Picture> {
    let upright = rotated(screen, -turns)?;
    let said = strips.filter(|strips| strips.caption_at(seconds).is_some());
    if said.is_none() && (upright.width(), upright.height()) == canvas {
        return Some(upright);
    }
    let bitmap = Bitmap::rgba(canvas.0, canvas.1)?;
    let (width, height) = (upright.width() as f64, upright.height() as f64);
    let scale = (canvas.0 as f64 / width).min(canvas.1 as f64 / height);
    let size = CGSize { width: (width * scale).round(), height: (height * scale).round() };
    let origin = CGPoint {
        x: ((canvas.0 as f64 - size.width) / 2.0).round(),
        y: ((canvas.1 as f64 - size.height) / 2.0).round(),
    };
    bitmap.draw(&upright, CGRect { origin, size });
    if let Some(strips) = said {
        strips.draw(seconds, &bitmap);
    }
    bitmap.picture()
}
