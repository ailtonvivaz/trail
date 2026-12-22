//! Movies written and read back for the tests.

use std::path::Path;
use std::ptr;
use std::thread;
use std::time::Duration;

use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAsset, AVAssetReader, AVAssetReaderTrackOutput, AVAssetWriter, AVAssetWriterInput,
    AVAssetWriterInputPixelBufferAdaptor, AVFileTypeQuickTimeMovie, AVMediaTypeVideo,
};
use objc2_core_media::{CMFormatDescription, CMTime};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
};
use trail_daemon_services::{CaptureVideoSource, DaemonVideoCodec};
use trail_media_drawing::VideoCaption;
use trail_runtime::VideoTimeMap;

use super::audio::AudioTrack;
use super::foundation::file_url;
use super::subtitle::CaptionTrack;
use super::{asset, composition, movie, pixel, pooled, time, writer};
use crate::export_queue::Cancellation;

struct Picture {
    writer: Retained<AVAssetWriter>,
    input: Retained<AVAssetWriterInput>,
    adaptor: Retained<AVAssetWriterInputPixelBufferAdaptor>,
}

/// An H.264 writer, not yet started.
fn open(file: &Path, width: usize, height: usize) -> Picture {
    let writer = if file.extension().is_some_and(|extension| extension == "mov") {
        // SAFETY: a file URL and the framework's own file type.
        unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&file_url(file), AVFileTypeQuickTimeMovie.unwrap()) }
            .unwrap()
    } else {
        writer::mpeg4(file).unwrap()
    };
    let input = writer::video_input(DaemonVideoCodec::H264, width, height, 2_000_000, Some(false)).unwrap();
    // SAFETY: the input is new and not yet written to.
    let adaptor = unsafe {
        AVAssetWriterInputPixelBufferAdaptor::assetWriterInputPixelBufferAdaptorWithAssetWriterInput_sourcePixelBufferAttributes(
            &input, None,
        )
    };
    assert!(writer::add(&writer, &input));
    Picture { writer, input, adaptor }
}

fn start(picture: &Picture) {
    // SAFETY: the writer is configured and not started.
    unsafe {
        assert!(picture.writer.startWriting(), "{}", writer::failure(&picture.writer));
        picture.writer.startSessionAtSourceTime(time::zero());
    }
}

/// A buffer filled with one 32BGRA color.
fn solid(width: usize, height: usize, color: [u8; 4]) -> objc2_core_foundation::CFRetained<CVPixelBuffer> {
    let buffer = pixel::Pool::new(width, height).unwrap().buffer().unwrap();
    // SAFETY: the buffer is locked while its bytes are written, within its rows and width.
    unsafe {
        assert_eq!(CVPixelBufferLockBaseAddress(&buffer, CVPixelBufferLockFlags::empty()), 0);
        let base: *mut u8 = CVPixelBufferGetBaseAddress(&buffer).cast();
        let stride = CVPixelBufferGetBytesPerRow(&buffer);
        for row in 0..CVPixelBufferGetHeight(&buffer) {
            for column in 0..width {
                ptr::copy_nonoverlapping(color.as_ptr(), base.add(row * stride + column * 4), 4);
            }
        }
        CVPixelBufferUnlockBaseAddress(&buffer, CVPixelBufferLockFlags::empty());
    }
    buffer
}

fn append(picture: &Picture, buffer: &CVPixelBuffer, at: CMTime, mut while_waiting: impl FnMut()) {
    // SAFETY: the input is alive.
    while !unsafe { picture.input.isReadyForMoreMediaData() } {
        assert!(writer::is_writing(&picture.writer), "{}", writer::failure(&picture.writer));
        while_waiting();
        thread::sleep(Duration::from_millis(5));
    }
    // SAFETY: the input is ready and the buffer alive.
    assert!(unsafe { picture.adaptor.appendPixelBuffer_withPresentationTime(buffer, at) });
}

/// A movie of one color that shows a new picture at each of `times` (seconds), and ends at `end`.
pub(crate) fn write_movie(
    file: &Path,
    (width, height): (usize, usize),
    color: [u8; 4],
    times: &[f64],
    end: Option<f64>,
) {
    let at = |seconds: f64| time::time((seconds * 600.0).round() as i64, 600);
    pooled(|| {
        let picture = open(file, width, height);
        start(&picture);
        let buffer = solid(width, height, color);
        for seconds in times {
            append(&picture, &buffer, at(*seconds), || {});
        }
        // SAFETY: the writer is writing.
        unsafe {
            picture.input.markAsFinished();
            if let Some(end) = end {
                picture.writer.endSessionAtSourceTime(at(end));
            }
        }
        writer::finish(&picture.writer).unwrap();
    });
}

/// `seconds` of a small gray picture at 10 frames a second, with captions and sound written beside
/// it as the exporters drive them: after each picture, and while the picture waits for the writer.
pub(crate) fn write_captioned_movie(file: &Path, seconds: u64, captions: &[VideoCaption], sound: Option<&Path>) {
    pooled(|| {
        let picture = open(file, 64, 64);
        let mut audio = sound.map(|sound| {
            AudioTrack::attach(sound, 0, seconds * 1_000_000_000, None, &picture.writer).expect("sound attaches")
        });
        let mut subtitles = CaptionTrack::attach(captions, seconds as f64, &picture.writer).expect("captions attach");
        start(&picture);
        let buffer = solid(64, 64, [128, 128, 128, 255]);
        for frame in 0..seconds * 10 {
            let at = time::time(frame as i64, 10);
            let ahead = time::add(at, time::time(600, 600));
            let mut pump = || {
                if let Some(audio) = &mut audio {
                    audio.pump(ahead);
                }
                subtitles.pump();
            };
            append(&picture, &buffer, at, &mut pump);
            pump();
        }
        // SAFETY: the input is writing.
        unsafe { picture.input.markAsFinished() };
        let cancellation = Cancellation::default();
        if let Some(audio) = &mut audio {
            audio.drain(Some(&mut subtitles), &picture.writer, &cancellation).unwrap();
        }
        subtitles.drain(&picture.writer, &cancellation).unwrap();
        // SAFETY: the writer is writing.
        unsafe { picture.writer.endSessionAtSourceTime(time::time(seconds as i64, 1)) };
        writer::finish(&picture.writer).unwrap();
    });
}

/// Drains a caption track whose writer was cancelled: the result, and whether the track is finished.
pub(crate) fn drain_after_cancel(file: &Path) -> (Result<(), String>, bool) {
    pooled(|| {
        let picture = open(file, 64, 64);
        let captions = [VideoCaption::new("OK", 0.0, 1.0)];
        let mut subtitles = CaptionTrack::attach(&captions, 2.0, &picture.writer).expect("captions attach");
        start(&picture);
        // SAFETY: the writer is writing.
        unsafe { picture.writer.cancelWriting() };
        let drained = subtitles.drain(&picture.writer, &Cancellation::default());
        (drained, subtitles.is_finished())
    })
}

/// The media type of every track, sorted (`soun`, `sbtl`, `vide`).
#[allow(deprecated)]
pub(crate) fn track_kinds(file: &Path) -> Vec<String> {
    pooled(|| {
        let asset = asset::open(file);
        // SAFETY: the asset and its tracks are alive.
        let mut kinds: Vec<String> =
            unsafe { asset.tracks() }.to_vec().iter().map(|track| unsafe { track.mediaType() }.to_string()).collect();
        kinds.sort();
        kinds
    })
}

/// The four-character code of the first video track's format.
#[allow(deprecated)]
pub(crate) fn video_codec(file: &Path) -> Option<u32> {
    pooled(|| {
        let asset = asset::open(file);
        // SAFETY: a constant string the framework exports for the life of the process.
        let track = asset::tracks(&asset, unsafe { AVMediaTypeVideo }).into_iter().next()?;
        // SAFETY: the track is alive, and a video track's descriptions are format descriptions.
        unsafe {
            let descriptions = track.formatDescriptions();
            let first = descriptions.firstObject()?;
            let description = &*Retained::as_ptr(&first).cast::<CMFormatDescription>();
            Some(description.media_sub_type())
        }
    })
}

/// Each decoded picture's time in seconds and its green byte at `x`, `y` (rows from the top).
pub(crate) fn greens(file: &Path, x: usize, y: usize) -> Vec<(f64, u8)> {
    pooled(|| {
        let source = asset::open(file);
        let view: &AVAsset = &source;
        // SAFETY: a constant string the framework exports for the life of the process.
        let track = asset::tracks(view, unsafe { AVMediaTypeVideo }).into_iter().next().expect("a video track");
        let attributes = pixel::attributes(None);
        // SAFETY: the reader and output are new; a `CFDictionary` of strings is toll-free bridged
        // to the settings dictionary.
        let (reader, output) = unsafe {
            let settings = &*(ptr::from_ref(&*attributes).cast::<super::foundation::Settings>());
            let reader = AVAssetReader::assetReaderWithAsset_error(view).unwrap();
            let output =
                AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&track, Some(settings));
            reader.addOutput(&output);
            assert!(reader.startReading());
            (reader, output)
        };
        let mut pictures = Vec::new();
        // SAFETY: the reader is reading.
        while let Some(sample) = unsafe { output.copyNextSampleBuffer() } {
            // SAFETY: the sample is alive.
            let (at, buffer) = unsafe { (sample.presentation_time_stamp(), sample.image_buffer()) };
            let Some(buffer) = buffer else { continue };
            // SAFETY: the buffer is locked while the byte, within its bounds, is read.
            let green = unsafe {
                assert_eq!(CVPixelBufferLockBaseAddress(&buffer, CVPixelBufferLockFlags::ReadOnly), 0);
                let base: *const u8 = CVPixelBufferGetBaseAddress(&buffer).cast();
                let green = *base.add(y * CVPixelBufferGetBytesPerRow(&buffer) + x * 4 + 1);
                CVPixelBufferUnlockBaseAddress(&buffer, CVPixelBufferLockFlags::ReadOnly);
                green
            };
            pictures.push((time::seconds(at), green));
        }
        drop(reader);
        pictures
    })
}

/// The length in seconds of a composition of `file`'s first `seconds` once `map` is applied.
#[allow(deprecated)]
pub(crate) fn edited_duration(file: &Path, seconds: u64, map: &VideoTimeMap) -> f64 {
    pooled(|| {
        let source = asset::open(file);
        // SAFETY: a constant string the framework exports for the life of the process.
        let media_type = unsafe { AVMediaTypeVideo };
        let track = asset::tracks(&source, media_type).into_iter().next().expect("a video track");
        let laid = composition::new();
        let target = composition::add_track(&laid, media_type).expect("a composition track");
        let length = time::nanoseconds(seconds * 1_000_000_000);
        composition::insert(&target, time::zero(), length, &track, time::zero()).unwrap();
        composition::apply(map, &laid);
        // SAFETY: the composition is alive.
        time::seconds(unsafe { laid.duration() })
    })
}

/// The video's movie: how many stretches of its picture are empty, and its length in seconds.
#[allow(deprecated)]
pub(crate) fn movie_gaps(video: &CaptureVideoSource) -> (usize, f64) {
    pooled(|| {
        let movie = movie::make(video).unwrap();
        let view: &AVAsset = &movie.composition;
        // SAFETY: a constant string the framework exports for the life of the process.
        let track = asset::tracks(view, unsafe { AVMediaTypeVideo }).into_iter().next().expect("a video track");
        // SAFETY: the track and its segments are alive.
        let empty = unsafe { track.segments() }.to_vec().iter().filter(|segment| unsafe { segment.isEmpty() }).count();
        (empty, time::seconds(movie.duration))
    })
}
