//! The reading and writing of an unframed export.

use std::thread;
use std::time::Duration;

use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAsset, AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetWriter, AVAssetWriterInput,
    AVAssetWriterInputPixelBufferAdaptor, AVMediaTypeVideo,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::CMTime;
use objc2_core_video::{CVPixelBuffer, CVPixelBufferPool};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_media_drawing::{CGSize, VideoCaption, VideoCaptionStrips};
use trail_runtime::{ScreenVideoSegment, ScreenVideoSound};

use super::audio::AudioTrack;
use super::foundation::error_text;
use super::pixel::{self, Upright, VisibleRect};
use super::subtitle::CaptionTrack;
use super::{asset, pooled, time, writer};
use crate::LOG;
use crate::export_queue::Cancellation;
use crate::timeline_reading::VideoTimelineReading;
use trail_daemon_services::PlainVideoExport;

pub(crate) struct Written {
    pub size: (usize, usize),
    pub frames: u64,
    pub duration_nanoseconds: u64,
}

fn internal(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, message)
}

struct Export<'a> {
    writer: Retained<AVAssetWriter>,
    input: Retained<AVAssetWriterInput>,
    adaptor: Retained<AVAssetWriterInputPixelBufferAdaptor>,
    audio: Option<AudioTrack>,
    subtitles: Option<CaptionTrack>,
    strips: Option<VideoCaptionStrips>,
    /// When the drawn caption changes, in whole milliseconds and in order.
    changes: Vec<i64>,
    next_change: usize,
    frames: u64,
    last_time: Option<CMTime>,
    /// The last picture as the screen showed it, without a caption.
    last_picture: Option<CFRetained<CVPixelBuffer>>,
    cancellation: &'a Cancellation,
}

pub(crate) fn write(
    export: &PlainVideoExport,
    segments: &[ScreenVideoSegment],
    timeline: &VideoTimelineReading,
    canvas: (usize, usize),
    source_duration: u64,
    cancellation: &Cancellation,
) -> TrailResult<Written> {
    let map = export.time_map.as_ref();
    // The movie runs on the edited clock: a picture inside a removed stretch is left out (the
    // stretch is still, so the picture before it stays right), one inside a sped-up stretch plays
    // sooner.
    let duration = map.map_or(source_duration, |map| map.output_duration());

    let writer = writer::mpeg4(&export.file).map_err(internal)?;
    // About 8 Mbps for a phone screen; the screen's flat areas need far less.
    let bit_rate = (canvas.0 * canvas.1 * 3).max(2_000_000);
    let input = writer::video_input(export.codec, canvas.0, canvas.1, bit_rate, Some(false)).map_err(internal)?;
    let attributes = pixel::attributes(Some(canvas));
    // SAFETY: a `CFDictionary` of strings is toll-free bridged to the settings dictionary, and the
    // input has not been added to a started writer.
    let adaptor = unsafe {
        let attributes = &*(std::ptr::from_ref(&*attributes).cast::<super::foundation::Settings>());
        AVAssetWriterInputPixelBufferAdaptor::assetWriterInputPixelBufferAdaptorWithAssetWriterInput_sourcePixelBufferAttributes(
            &input,
            Some(attributes),
        )
    };
    if !writer::add(&writer, &input) {
        return Err(internal("The export writer refused its video input."));
    }
    // The device's sound, if the video has it; one that cannot be used is left out.
    let audio = match &export.video.sound {
        ScreenVideoSound::Recorded(track) => AudioTrack::attach(
            &export.directory.join(&track.file),
            track.start_nanoseconds,
            source_duration,
            map,
            &writer,
        ),
        _ => None,
    };
    let mut captions: Vec<VideoCaption> = export.captions.iter().map(VideoCaption::from).collect();
    if let Some(map) = map {
        captions = crate::time_map_editing::captions(map, &captions);
    }
    let strips = VideoCaptionStrips::new(&captions, CGSize { width: canvas.0 as f64, height: canvas.1 as f64 });
    let changes = strips.as_ref().map(|strips| change_times(&strips.changes())).unwrap_or_default();
    let subtitles =
        CaptionTrack::attach(strips.as_ref().map_or(&[], VideoCaptionStrips::captions), duration as f64 / 1e9, &writer);
    let mut running = Export {
        writer,
        input,
        adaptor,
        audio,
        subtitles,
        strips,
        changes,
        next_change: 0,
        frames: 0,
        last_time: None,
        last_picture: None,
        cancellation,
    };
    // SAFETY: the writer is configured and not started.
    if !unsafe { running.writer.startWriting() } {
        running.cancel_tracks();
        return Err(internal(format!("The export file could not be opened: {}", writer::failure(&running.writer))));
    }
    // SAFETY: the writer is writing.
    unsafe { running.writer.startSessionAtSourceTime(time::zero()) };

    let end = time::nanoseconds(duration);
    match running.copy(export, segments, timeline, end, duration) {
        Ok(()) => {}
        Err(error) => {
            running.cancel_tracks();
            // SAFETY: the writer is alive.
            unsafe { running.writer.cancelWriting() };
            if let Err(remove) = std::fs::remove_file(&export.file) {
                LOG.debug("Failed export file could not be removed", &[("error.type", LogValue::error(&remove))]);
            }
            return Err(error);
        }
    }
    let ended = running.last_time.map_or(end, |last| if time::is_before(end, last) { last } else { end });
    // SAFETY: the writer is writing.
    unsafe { running.writer.endSessionAtSourceTime(ended) };
    writer::finish(&running.writer).map_err(|error| internal(format!("The export did not complete: {error}")))?;
    Ok(Written { size: canvas, frames: running.frames, duration_nanoseconds: duration })
}

/// Rounded up, so the picture written at each change is past it and shows what comes after it,
/// never what came before.
fn change_times(seconds: &[f64]) -> Vec<i64> {
    let mut milliseconds: Vec<i64> = seconds.iter().map(|change| (change * 1_000.0).ceil() as i64).collect();
    milliseconds.sort_unstable();
    milliseconds.dedup();
    milliseconds
}

impl Export<'_> {
    fn cancel_tracks(&mut self) {
        if let Some(audio) = &mut self.audio {
            audio.cancel();
        }
        if let Some(subtitles) = &mut self.subtitles {
            subtitles.cancel();
        }
    }

    fn check(&self) -> TrailResult<()> {
        if self.cancellation.is_cancelled() { Err(internal("The export was cancelled.")) } else { Ok(()) }
    }

    fn pump(&mut self, ahead: CMTime) {
        if let Some(audio) = &mut self.audio {
            audio.pump(ahead);
        }
        if let Some(subtitles) = &mut self.subtitles {
            subtitles.pump();
        }
    }

    fn wait_until_ready(&mut self, ahead: CMTime) -> TrailResult<()> {
        // SAFETY: the input is alive.
        while !unsafe { self.input.isReadyForMoreMediaData() } {
            self.check()?;
            if !writer::is_writing(&self.writer) {
                return Err(internal(format!("The export writer stopped: {}", writer::failure(&self.writer))));
            }
            self.pump(ahead);
            thread::sleep(Duration::from_millis(5));
        }
        Ok(())
    }

    fn pool(&self) -> TrailResult<Retained<CVPixelBufferPool>> {
        // SAFETY: the adaptor is alive.
        unsafe { self.adaptor.pixelBufferPool() }
            .ok_or_else(|| internal(format!("The export writer has no pixel pool: {}", writer::failure(&self.writer))))
    }

    fn append(&mut self, picture: &CVPixelBuffer, at: CMTime) -> bool {
        // SAFETY: the adaptor and the buffer are alive and the input is ready.
        unsafe { self.adaptor.appendPixelBuffer_withPresentationTime(picture, at) }
    }

    fn refused(&self) -> TrailError {
        internal(format!("The export writer refused a frame: {}", writer::failure(&self.writer)))
    }

    /// `picture` with the caption said at `at` drawn on a copy, so `picture` stays as the screen
    /// showed it; `picture` itself while nothing is said.
    fn captioned(
        &self,
        picture: &CFRetained<CVPixelBuffer>,
        at: CMTime,
        pool: &CVPixelBufferPool,
    ) -> TrailResult<CFRetained<CVPixelBuffer>> {
        let seconds = time::seconds(at);
        let Some(strips) = self.strips.as_ref().filter(|strips| strips.caption_at(seconds).is_some()) else {
            return Ok(picture.clone());
        };
        let copy =
            pixel::buffer_from(pool).map_err(|_| internal("The export pixel pool is exhausted.").retryable(true))?;
        let (width, height) = pixel::size(picture);
        pixel::copy_rect(picture, VisibleRect { x: 0, y: 0, width, height }, &copy)
            .map_err(|_| internal("A video frame could not be copied to draw its caption."))?;
        strips.draw_on_buffer(seconds, &copy);
        Ok(copy)
    }

    fn copy(
        &mut self,
        export: &PlainVideoExport,
        segments: &[ScreenVideoSegment],
        timeline: &VideoTimelineReading,
        end: CMTime,
        duration: u64,
    ) -> TrailResult<()> {
        let mut transform = Upright::new().map_err(internal)?;
        for segment in segments {
            self.check()?;
            self.copy_segment(export, segment, timeline, &mut transform, end, duration)?;
        }
        // The writer gives the last sample no duration up to the end: the last picture is drawn
        // again just before it, so the export lasts as long as the video.
        let closing = time::subtract(end, time::milliseconds(1));
        if let (Some(picture), Some(last)) = (self.last_picture.clone(), self.last_time)
            && time::is_before(last, closing)
        {
            let pool = self.pool()?;
            // A caption that comes or goes after the screen's last change, then the closing picture.
            let mut times: Vec<CMTime> = self
                .changes
                .iter()
                .map(|change| time::milliseconds(*change))
                .filter(|change| time::is_before(last, *change) && time::is_before(*change, closing))
                .collect();
            times.push(closing);
            for at in times {
                self.check()?;
                self.wait_until_ready(end)?;
                let again = self.captioned(&picture, at, &pool)?;
                if !self.append(&again, at) {
                    break;
                }
                self.last_time = Some(at);
            }
        }
        // SAFETY: the input is alive and writing.
        unsafe { self.input.markAsFinished() };
        if let Some(audio) = &mut self.audio {
            audio.drain(self.subtitles.as_mut(), &self.writer, self.cancellation).map_err(internal)?;
        }
        if let Some(subtitles) = &mut self.subtitles {
            subtitles.drain(&self.writer, self.cancellation).map_err(internal)?;
        }
        Ok(())
    }

    fn copy_segment(
        &mut self,
        export: &PlainVideoExport,
        segment: &ScreenVideoSegment,
        timeline: &VideoTimelineReading,
        transform: &mut Upright,
        end: CMTime,
        duration: u64,
    ) -> TrailResult<()> {
        let unreadable = |reason: String| internal(format!("A video segment could not be read: {reason}"));
        let source_asset = asset::open(&export.directory.join(&segment.file));
        let view: &AVAsset = &source_asset;
        // SAFETY: the asset is alive.
        let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(view) }
            .map_err(|error| unreadable(error_text(Some(error))))?;
        // SAFETY: a constant string the framework exports for the life of the process.
        let Some(track) = asset::tracks(view, unsafe { AVMediaTypeVideo }).into_iter().next() else {
            return Ok(());
        };
        let attributes = pixel::attributes(None);
        // SAFETY: the dictionary is toll-free bridged and holds what its keys ask.
        let output = unsafe {
            let attributes = &*(std::ptr::from_ref(&*attributes).cast::<super::foundation::Settings>());
            AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&track, Some(attributes))
        };
        // SAFETY: the reader and output are new.
        unsafe {
            output.setAlwaysCopiesSampleData(false);
            if !reader.canAddOutput(&output) {
                return Err(unreadable("reader".to_owned()));
            }
            reader.addOutput(&output);
            if !reader.startReading() {
                return Err(unreadable(error_text(reader.error())));
            }
        }
        let map = export.time_map.as_ref();
        let visible = (segment.pixel_size.width.max(0) as usize, segment.pixel_size.height.max(0) as usize);
        loop {
            // Each frame's Objective-C objects go as it does.
            let more = pooled(|| -> TrailResult<bool> {
                // SAFETY: the reader is reading.
                let Some(sample) = (unsafe { output.copyNextSampleBuffer() }) else { return Ok(false) };
                self.check()?;
                // SAFETY: the sample is alive.
                let Some(source) = (unsafe { sample.image_buffer() }) else { return Ok(true) };
                // SAFETY: as above.
                let recorded = unsafe { sample.presentation_time_stamp() };
                let at = (time::seconds(recorded).max(0.0) * 1_000_000_000.0) as u64;
                let shown_at = match map {
                    Some(map) => match map.output_time(at.min(map.duration)) {
                        Some(output) => time::nanoseconds(output),
                        None => return Ok(true),
                    },
                    None => recorded,
                };
                if self.last_time.is_some_and(|last| !time::is_before(last, shown_at)) {
                    return Ok(true);
                }
                let pool = self.pool()?;
                let picture =
                    transform.upright(&source, visible, timeline.quarter_turns(at), &pool).map_err(internal)?;
                let ahead = time::add(shown_at, time::time(600, 600));
                if let (Some(previous), Some(_)) = (self.last_picture.clone(), self.last_time) {
                    while let Some(change) = self.changes.get(self.next_change).map(|c| time::milliseconds(*c)) {
                        if !time::is_before(change, shown_at) {
                            break;
                        }
                        self.check()?;
                        self.next_change += 1;
                        if self.last_time.is_some_and(|last| !time::is_before(last, change)) {
                            continue;
                        }
                        self.wait_until_ready(ahead)?;
                        let again = self.captioned(&previous, change, &pool)?;
                        if !self.append(&again, change) {
                            return Err(self.refused());
                        }
                        self.last_time = Some(change);
                        self.frames += 1;
                    }
                }
                self.wait_until_ready(ahead)?;
                let shown = self.captioned(&picture, shown_at, &pool)?;
                if !self.append(&shown, shown_at) {
                    return Err(self.refused());
                }
                self.pump(ahead);
                self.last_time = Some(shown_at);
                self.last_picture = Some(picture);
                self.frames += 1;
                if duration > 0 {
                    (export.progress)(time::seconds(shown_at) / time::seconds(end));
                }
                Ok(true)
            })?;
            if !more {
                break;
            }
        }
        // SAFETY: the reader is alive.
        if unsafe { reader.status() } == AVAssetReaderStatus::Failed {
            // SAFETY: as above.
            return Err(internal(format!(
                "A video segment stopped reading: {}",
                error_text(unsafe { reader.error() })
            )));
        }
        Ok(())
    }
}
