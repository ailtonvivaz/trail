//! Exports a single-display video in its device frame: the video's composition, read one picture at
//! a time and written to the file, so memory stays flat; the GPU draws, the hardware encodes. Also
//! the first picture of such a video.

use std::path::Path;
use std::ptr::NonNull;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAsset, AVAssetImageGenerator, AVAssetReader, AVAssetReaderStatus, AVAssetReaderVideoCompositionOutput,
    AVAssetWriter, AVAssetWriterInput, AVMediaTypeVideo,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{CMSampleBuffer, CMTime};
use objc2_core_video::CVPixelBuffer;
use objc2_foundation::NSArray;
use trail_daemon_services::{CaptureVideoSegment, CaptureVideoSource, DaemonVideoCodec};
use trail_media_drawing::{
    CGImage, CGPoint, CGRect, CGSize, CaptureFrameRenderer, Picture, ScreenSource, VideoCaption,
};

use super::audio::AudioTrack;
use super::compositor::{self, Instruction, ScreenPainter};
use super::foundation::error_text;
use super::subtitle::CaptionTrack;
use super::{asset, movie, pooled, time, writer};
use crate::bit_rate::average_bit_rate;
use crate::export_queue::Cancellation;

/// Draws the framed device around each decoded screen.
struct FramePainter {
    renderer: CaptureFrameRenderer,
    visible: Option<(f64, f64)>,
}

impl ScreenPainter for FramePainter {
    fn paint(&self, screen: Option<&CVPixelBuffer>, t: u64, output: &CVPixelBuffer) {
        let screen = screen.map(|buffer| ScreenSource::Buffer { buffer, visible: self.visible });
        self.renderer.render_to_buffer(screen, t, output);
    }
}

struct Tracks {
    input: Retained<AVAssetWriterInput>,
    audio: Option<AudioTrack>,
    subtitles: Option<CaptionTrack>,
}

impl Tracks {
    fn pump(&mut self, ahead: CMTime) {
        if let Some(audio) = &mut self.audio {
            audio.pump(ahead);
        }
        if let Some(subtitles) = &mut self.subtitles {
            subtitles.pump();
        }
    }

    fn cancel(&mut self) {
        if let Some(audio) = &mut self.audio {
            audio.cancel();
        }
        if let Some(subtitles) = &mut self.subtitles {
            subtitles.cancel();
        }
    }
}

/// Writes `video`, drawn by `renderer`, to `file`.
pub(crate) fn export(
    video: &CaptureVideoSource,
    renderer: CaptureFrameRenderer,
    codec: DaemonVideoCodec,
    file: &Path,
    progress: &Arc<dyn Fn(f64) + Send + Sync>,
    cancellation: &Cancellation,
) -> Result<(), String> {
    let movie = movie::make(video)?;
    let size = renderer.canvas();
    let canvas = (size.width as usize, size.height as usize);
    let time_map = video.time_map.clone().filter(|map| !map.edits.is_empty());
    let parts: Vec<VideoCaption> = match &time_map {
        Some(map) => crate::time_map_editing::captions(map, renderer.caption_parts()),
        None => renderer.caption_parts().to_vec(),
    };
    let visible = movie.visible_size.map(|(width, height)| (width as f64, height as f64));
    let composition = compositor::video_composition(
        Instruction {
            range: time::range(time::zero(), movie.duration),
            track_id: movie.track_id,
            painter: Arc::new(FramePainter { renderer, visible }),
            time_map: time_map.clone(),
        },
        canvas,
    );

    let view: &AVAsset = &movie.composition;
    // SAFETY: the composition is alive.
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(view) }.map_err(|error| error_text(Some(error)))?;
    // SAFETY: a constant string the framework exports for the life of the process.
    let video_tracks = NSArray::from_retained_slice(&asset::tracks(view, unsafe { AVMediaTypeVideo }));
    // SAFETY: the tracks are the reader's asset's, and the settings ask for 32BGRA.
    let output = unsafe {
        let output =
            AVAssetReaderVideoCompositionOutput::assetReaderVideoCompositionOutputWithVideoTracks_videoSettings(
                &video_tracks,
                Some(&compositor::buffer_settings()),
            );
        output.setVideoComposition(Some(&composition));
        if !reader.canAddOutput(&output) {
            return Err("reader".to_owned());
        }
        reader.addOutput(&output);
        output
    };

    if file.exists() {
        std::fs::remove_file(file).map_err(|error| error.to_string())?;
    }
    let writer = writer::mpeg4(file)?;
    let input = writer::video_input(codec, canvas.0, canvas.1, average_bit_rate(canvas, false), None)?;
    if !writer::add(&writer, &input) {
        return Err("input".to_owned());
    }
    // The device's sound, if the video has it; one that cannot be used is left out. It is cut on
    // the recording's clock, before the time map edits it.
    let end =
        time_map.as_ref().map_or_else(|| (time::seconds(movie.duration).max(0.0) * 1e9) as u64, |map| map.duration);
    let audio = video.audio.as_ref().and_then(|sound| {
        AudioTrack::attach(
            &video.folder.join(&sound.file),
            sound.start_milliseconds.saturating_mul(1_000_000),
            end,
            time_map.as_ref(),
            &writer,
        )
    });
    // What the screen reader said, drawn on the picture above and as a subtitle track the player
    // offers.
    let subtitles = CaptionTrack::attach(&parts, time::seconds(movie.duration), &writer);
    let mut tracks = Tracks { input, audio, subtitles };
    // SAFETY: the reader and writer are configured and not started.
    unsafe {
        if !reader.startReading() {
            tracks.cancel();
            return Err(error_text(reader.error()));
        }
        if !writer.startWriting() {
            tracks.cancel();
            reader.cancelReading();
            return Err(writer::failure(&writer));
        }
        writer.startSessionAtSourceTime(time::zero());
    }

    let seconds = time::seconds(movie.duration);
    let written = (|| {
        let mut written = 0u64;
        loop {
            // Each picture's Objective-C objects go as it does.
            let more = pooled(|| -> Result<bool, String> {
                // SAFETY: the reader is reading.
                let Some(sample) = (unsafe { output.copyNextSampleBuffer() }) else { return Ok(false) };
                append(&sample, &mut tracks, &writer, cancellation)?;
                written += 1;
                if written.is_multiple_of(15) && seconds > 0.0 {
                    // SAFETY: the sample is alive.
                    let at = time::seconds(unsafe { sample.presentation_time_stamp() });
                    progress((at / seconds).min(1.0));
                }
                Ok(true)
            })?;
            if !more {
                break;
            }
        }
        // SAFETY: the reader and input are alive.
        unsafe {
            if reader.status() == AVAssetReaderStatus::Failed {
                return Err(error_text(reader.error()));
            }
            tracks.input.markAsFinished();
        }
        if let Some(audio) = &mut tracks.audio {
            audio.drain(tracks.subtitles.as_mut(), &writer, cancellation)?;
        }
        if let Some(subtitles) = &mut tracks.subtitles {
            subtitles.drain(&writer, cancellation)?;
        }
        Ok(())
    })();
    if let Err(error) = written {
        tracks.cancel();
        // SAFETY: the reader and writer are alive.
        unsafe {
            reader.cancelReading();
            writer.cancelWriting();
        }
        return Err(error);
    }
    // SAFETY: the writer is writing.
    unsafe { writer.endSessionAtSourceTime(movie.duration) };
    writer::finish(&writer)?;
    progress(1.0);
    Ok(())
}

fn append(
    sample: &CMSampleBuffer,
    tracks: &mut Tracks,
    writer: &AVAssetWriter,
    cancellation: &Cancellation,
) -> Result<(), String> {
    if cancellation.is_cancelled() {
        return Err("cancelled".to_owned());
    }
    // SAFETY: the sample is alive.
    let at = unsafe { sample.presentation_time_stamp() };
    let ahead = time::add(at, time::time(600, 600));
    // SAFETY: the input is alive.
    while !unsafe { tracks.input.isReadyForMoreMediaData() } {
        if cancellation.is_cancelled() {
            return Err("cancelled".to_owned());
        }
        if !writer::is_writing(writer) {
            return Err(writer::failure(writer));
        }
        tracks.pump(ahead);
        thread::sleep(Duration::from_millis(5));
    }
    // SAFETY: the input is ready and the sample alive.
    if !unsafe { tracks.input.appendSampleBuffer(sample) } {
        return Err(writer::failure(writer));
    }
    tracks.pump(ahead);
    Ok(())
}

/// The picture of `segment` just past its start, without the encoder's padding (a physical
/// iPhone's HEVC is 1216×2656 for a 1206×2622 screen, on the right and bottom).
#[allow(deprecated)]
pub(crate) fn first_picture(video: &CaptureVideoSource, segment: &CaptureVideoSegment) -> Result<Picture, String> {
    let asset = asset::open(&video.folder.join(&segment.file));
    // The segment opens on a black picture; its first real one lands just after its start.
    let at = time::milliseconds(i64::try_from(segment.start_milliseconds).unwrap_or(i64::MAX - 2) + 2);
    // SAFETY: the generator is new and configured before it is asked for a picture.
    let image = unsafe {
        let generator = AVAssetImageGenerator::assetImageGeneratorWithAsset(&asset);
        generator.setRequestedTimeToleranceBefore(time::zero());
        generator.setRequestedTimeToleranceAfter(time::zero());
        generator.copyCGImageAtTime_actualTime_error(at, std::ptr::null_mut())
    }
    .map_err(|error| error_text(Some(error)))?;
    // SAFETY: the image is alive; this takes a reference of its own.
    let image: CFRetained<CGImage> = unsafe { CFRetained::retain(NonNull::from(&*image)) };
    let raw = Picture::from_cg(image);
    let (width, height) = (usize::try_from(segment.width).unwrap_or(0), usize::try_from(segment.height).unwrap_or(0));
    let padded = width > 0
        && height > 0
        && width <= raw.width()
        && height <= raw.height()
        && (width < raw.width() || height < raw.height());
    let area =
        CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: CGSize { width: width as f64, height: height as f64 } };
    Ok(padded.then(|| raw.cropped(area)).flatten().unwrap_or(raw))
}
