//! The movie writer: creating it, its video input and waiting for it to finish.

use std::path::Path;
use std::sync::mpsc;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAssetWriter, AVAssetWriterInput, AVAssetWriterStatus, AVFileTypeMPEG4, AVMediaTypeVideo,
    AVVideoAllowFrameReorderingKey, AVVideoAverageBitRateKey, AVVideoCodecKey, AVVideoCodecTypeH264,
    AVVideoCodecTypeHEVC, AVVideoCompressionPropertiesKey, AVVideoHeightKey, AVVideoWidthKey,
};
use trail_daemon_services::DaemonVideoCodec;

use super::foundation::{error_text, file_url, key, number, object, settings};

pub(crate) fn mpeg4(file: &Path) -> Result<Retained<AVAssetWriter>, String> {
    // SAFETY: a constant string the framework exports for the life of the process.
    let file_type = unsafe { AVFileTypeMPEG4 }.ok_or("the MPEG-4 file type is missing")?;
    // SAFETY: a file URL and the framework's own file type.
    unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&file_url(file), file_type) }
        .map_err(|error| error_text(Some(error)))
}

/// An H.264 or HEVC input of `width` × `height` that takes its pictures as fast as it can.
pub(crate) fn video_input(
    codec: DaemonVideoCodec,
    width: usize,
    height: usize,
    bit_rate: usize,
    allows_reordering: Option<bool>,
) -> Result<Retained<AVAssetWriterInput>, String> {
    // SAFETY: constant strings the framework exports for the life of the process.
    let (codec_key, width_key, height_key, compression_key, rate_key, reordering_key, codec_type, media_type) = unsafe {
        (
            key(AVVideoCodecKey)?,
            key(AVVideoWidthKey)?,
            key(AVVideoHeightKey)?,
            key(AVVideoCompressionPropertiesKey)?,
            key(AVVideoAverageBitRateKey)?,
            key(AVVideoAllowFrameReorderingKey)?,
            match codec {
                DaemonVideoCodec::H264 => AVVideoCodecTypeH264,
                DaemonVideoCodec::Hevc => AVVideoCodecTypeHEVC,
            }
            .ok_or("the video codec is missing")?,
            AVMediaTypeVideo.ok_or("the video media type is missing")?,
        )
    };
    let mut compression = vec![(rate_key, number(bit_rate as i64))];
    if let Some(allows) = allows_reordering {
        compression.push((reordering_key, super::foundation::boolean(allows)));
    }
    let output = settings(&[
        (codec_key, object(objc2::Message::retain(codec_type))),
        (width_key, number(width as i64)),
        (height_key, number(height as i64)),
        (compression_key, object(settings(&compression))),
    ]);
    // SAFETY: the settings hold what their keys ask.
    let input = unsafe { AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings(media_type, Some(&output)) };
    // SAFETY: the input is new.
    unsafe { input.setExpectsMediaDataInRealTime(false) };
    Ok(input)
}

pub(crate) fn add(writer: &AVAssetWriter, input: &AVAssetWriterInput) -> bool {
    // SAFETY: both are alive and the writer has not started.
    unsafe {
        if !writer.canAddInput(input) {
            return false;
        }
        writer.addInput(input);
    }
    true
}

pub(crate) fn failure(writer: &AVAssetWriter) -> String {
    // SAFETY: the writer is alive.
    error_text(unsafe { writer.error() })
}

pub(crate) fn is_writing(writer: &AVAssetWriter) -> bool {
    // SAFETY: the writer is alive.
    unsafe { writer.status() == AVAssetWriterStatus::Writing }
}

/// Finishes the file and waits until it is written.
#[allow(deprecated)]
pub(crate) fn finish(writer: &AVAssetWriter) -> Result<(), String> {
    let (finished, done) = mpsc::channel::<()>();
    let handler = RcBlock::new(move || {
        // The receiver waits below until this runs.
        let _ = finished.send(());
    });
    // SAFETY: the writer is alive and keeps the handler.
    unsafe { writer.finishWritingWithCompletionHandler(&handler) };
    done.recv().map_err(|_| "the writer did not answer".to_owned())?;
    // SAFETY: the writer is alive.
    match unsafe { writer.status() } {
        AVAssetWriterStatus::Completed => Ok(()),
        _ => Err(failure(writer)),
    }
}
