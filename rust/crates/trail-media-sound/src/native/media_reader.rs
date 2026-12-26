//! Decodes a recorded video's pictures and sound. Every call holds the calling thread.

use std::ffi::c_void;
use std::path::Path;
use std::ptr::NonNull;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_av_foundation::{
    AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetTrack, AVMediaType, AVMediaTypeAudio,
    AVMediaTypeVideo, AVURLAsset,
};
use objc2_avf_audio::{
    AVFormatIDKey, AVLinearPCMBitDepthKey, AVLinearPCMIsBigEndianKey, AVLinearPCMIsFloatKey,
    AVLinearPCMIsNonInterleaved,
};
use objc2_core_audio_types::kAudioFormatLinearPCM;
use objc2_core_foundation::CFString;
use objc2_core_media::{
    CMAudioFormatDescriptionGetStreamBasicDescription, CMSampleBuffer, CMTimeFlags, CMTimeRoundingMethod,
};
use objc2_core_video::{
    kCVPixelBufferHeightKey, kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelFormatType_32BGRA,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::pooled;
use trail_logging::LogValue;

use super::picture::Picture;
use super::support::{SoundError, file_url};
use crate::LOG;
use crate::video_picture_comparison::VideoPictureComparison;

/// A stretch of a file's sound.
pub(crate) struct SoundChunk {
    /// Interleaved samples; `None` when the data could not be read.
    pub samples: Option<Vec<f32>>,
    pub frames: usize,
    pub channels: usize,
    pub sample_rate: u32,
    /// From the file's start.
    pub at_nanoseconds: u64,
}

fn internal(message: &'static str) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, message)
}

fn open_asset(file: &Path) -> Retained<AVURLAsset> {
    // SAFETY: a file URL and no options.
    unsafe { AVURLAsset::URLAssetWithURL_options(&file_url(file), None) }
}

#[allow(deprecated)]
fn first_track(asset: &AVURLAsset, media_type: Option<&'static AVMediaType>) -> Option<Retained<AVAssetTrack>> {
    // SAFETY: a media type of the framework's; the synchronous load holds this thread, which is
    // what its caller gave it.
    unsafe { asset.tracksWithMediaType(media_type?) }.firstObject()
}

/// A started reader, cancelled when dropped.
struct Reader {
    reader: Retained<AVAssetReader>,
    output: Retained<AVAssetReaderTrackOutput>,
}

impl Reader {
    fn start(
        asset: &AVURLAsset,
        track: &AVAssetTrack,
        settings: &NSDictionary<NSString, AnyObject>,
        failure: &'static str,
    ) -> TrailResult<Self> {
        let failed = |cause: Option<SoundError>| {
            if let Some(cause) = cause {
                LOG.debug("A video file cannot be read", &[("cause", LogValue::error(&cause))]);
            }
            internal(failure)
        };
        // SAFETY: a live asset.
        let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(asset) }
            .map_err(|error| failed(Some(SoundError::of(&error))))?;
        // SAFETY: the track is the asset's, and the settings hold decoded-format keys and numbers.
        let output =
            unsafe { AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(track, Some(settings)) };
        // SAFETY: plain calls on a reader and an output made here, in the documented order.
        unsafe {
            output.setAlwaysCopiesSampleData(false);
            if !reader.canAddOutput(&output) {
                return Err(failed(None));
            }
            reader.addOutput(&output);
            if !reader.startReading() {
                return Err(failed(reader.error().map(|error| SoundError::of(&error))));
            }
        }
        Ok(Self { reader, output })
    }

    fn next(&self) -> Option<Retained<CMSampleBuffer>> {
        // SAFETY: the output was added to a reader that started.
        unsafe { self.output.copyNextSampleBuffer() }
    }

    fn completed(&self, failure: &'static str) -> TrailResult<()> {
        // SAFETY: property reads on a live reader.
        let (status, error) = unsafe { (self.reader.status(), self.reader.error()) };
        if status == AVAssetReaderStatus::Completed {
            return Ok(());
        }
        if let Some(error) = error {
            let cause = SoundError::of(&error);
            LOG.debug("A video file was not read to its end", &[("cause", LogValue::error(&cause))]);
        }
        Err(internal(failure))
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        // SAFETY: cancelling is allowed in any state.
        pooled(|| unsafe { self.reader.cancelReading() });
    }
}

/// The sample's time from the file's start; `None` when it has none or lies before it.
fn presentation_nanoseconds(sample: &CMSampleBuffer) -> Option<u64> {
    // SAFETY: a live sample buffer, and a plain conversion of its time.
    let time = unsafe {
        sample.presentation_time_stamp().convert_scale(1_000_000_000, CMTimeRoundingMethod::RoundHalfAwayFromZero)
    };
    let (flags, value) = (time.flags, time.value);
    let numeric = flags.contains(CMTimeFlags::Valid)
        && !flags.intersects(CMTimeFlags::PositiveInfinity | CMTimeFlags::NegativeInfinity | CMTimeFlags::Indefinite);
    if !numeric {
        return None;
    }
    u64::try_from(value).ok()
}

fn key(key: &'static CFString) -> &'static NSString {
    // SAFETY: CFString and NSString are toll-free bridged.
    unsafe { &*std::ptr::from_ref(key).cast::<NSString>() }
}

/// Calls `each` with every picture's time and pixels, decoded at the size they are compared at.
pub(crate) fn read_pictures(
    file: &Path,
    mut each: impl FnMut(u64, Option<Picture>) -> TrailResult<()>,
) -> TrailResult<()> {
    let reader = pooled(|| {
        let asset = open_asset(file);
        // SAFETY: a constant string the framework exports.
        let track = first_track(&asset, unsafe { AVMediaTypeVideo })
            .ok_or_else(|| TrailError::new(TrailErrorCode::InvalidArgument, "A video segment has no pictures."))?;
        // SAFETY: a property read on a loaded track.
        let natural = unsafe { track.naturalSize() };
        let (width, height) = VideoPictureComparison::comparison_size(
            natural.width.round().max(0.0) as usize,
            natural.height.round().max(0.0) as usize,
        );
        // SAFETY: constant strings the framework exports.
        let keys = unsafe {
            [key(kCVPixelBufferPixelFormatTypeKey), key(kCVPixelBufferWidthKey), key(kCVPixelBufferHeightKey)]
        };
        let values =
            [NSNumber::new_u32(kCVPixelFormatType_32BGRA), NSNumber::new_usize(width), NSNumber::new_usize(height)];
        let values: [&AnyObject; 3] = [&values[0], &values[1], &values[2]];
        let settings = NSDictionary::<NSString, AnyObject>::from_slices(&keys, &values);
        Reader::start(&asset, &track, &settings, "A video segment cannot be read.")
    })?;
    loop {
        let more = pooled(|| -> TrailResult<bool> {
            let Some(sample) = reader.next() else { return Ok(false) };
            let Some(at) = presentation_nanoseconds(&sample) else { return Ok(true) };
            // SAFETY: a live sample buffer; the image comes retained.
            let picture = unsafe { sample.image_buffer() }.map(Picture);
            each(at, picture)?;
            Ok(true)
        })?;
        if !more {
            break;
        }
    }
    reader.completed("A video segment could not be read to its end.")
}

/// Calls `each` with the file's sound as Float32; a file without a sound track has none.
pub(crate) fn read_sound(file: &Path, mut each: impl FnMut(SoundChunk) -> TrailResult<()>) -> TrailResult<()> {
    let reader = pooled(|| {
        let asset = open_asset(file);
        // SAFETY: a constant string the framework exports.
        let Some(track) = first_track(&asset, unsafe { AVMediaTypeAudio }) else {
            // SAFETY: the asset is live. A file that cannot be opened has no tracks either.
            #[allow(deprecated)]
            let readable = unsafe { asset.isReadable() };
            return if readable { Ok(None) } else { Err(internal("A video's sound cannot be read.")) };
        };
        // SAFETY: constant strings the framework exports.
        let keys = unsafe {
            (
                AVFormatIDKey,
                AVLinearPCMBitDepthKey,
                AVLinearPCMIsFloatKey,
                AVLinearPCMIsBigEndianKey,
                AVLinearPCMIsNonInterleaved,
            )
        };
        let (Some(format), Some(depth), Some(float), Some(big_endian), Some(planar)) = keys else {
            return Err(internal("A video's sound cannot be read."));
        };
        let values = [
            NSNumber::new_u32(kAudioFormatLinearPCM),
            NSNumber::new_u32(32),
            NSNumber::new_bool(true),
            NSNumber::new_bool(false),
            NSNumber::new_bool(false),
        ];
        let values: [&AnyObject; 5] = [&values[0], &values[1], &values[2], &values[3], &values[4]];
        let settings =
            NSDictionary::<NSString, AnyObject>::from_slices(&[format, depth, float, big_endian, planar], &values);
        Reader::start(&asset, &track, &settings, "A video's sound cannot be read.").map(Some)
    })?;
    let Some(reader) = reader else { return Ok(()) };
    loop {
        let more = pooled(|| -> TrailResult<bool> {
            let Some(sample) = reader.next() else { return Ok(false) };
            if let Some(chunk) = sound_chunk(&sample) {
                each(chunk)?;
            }
            Ok(true)
        })?;
        if !more {
            break;
        }
    }
    reader.completed("A video's sound could not be read to its end.")
}

fn sound_chunk(sample: &CMSampleBuffer) -> Option<SoundChunk> {
    // SAFETY: a live sample buffer of an audio output, so its format description is an audio one;
    // the stream description lives as long as the format, which is held here.
    let (description, block) = unsafe {
        let format = sample.format_description()?;
        let description = *CMAudioFormatDescriptionGetStreamBasicDescription(&format).as_ref()?;
        (description, sample.data_buffer()?)
    };
    let at_nanoseconds = presentation_nanoseconds(sample)?;
    // SAFETY: a live block buffer.
    let length = unsafe { block.data_length() };
    let mut samples = vec![0.0_f32; length / size_of::<f32>()];
    let status = match NonNull::new(samples.as_mut_ptr()) {
        // SAFETY: the destination holds the number of bytes asked for, no more than the block has.
        Some(destination) if !samples.is_empty() => unsafe {
            block.copy_data_bytes(0, size_of_val(samples.as_slice()), destination.cast::<c_void>())
        },
        _ => 0,
    };
    let channels = description.mChannelsPerFrame as usize;
    let frames = samples.len().checked_div(channels).unwrap_or(0);
    Some(SoundChunk {
        samples: (status == 0).then_some(samples),
        frames,
        channels,
        sample_rate: description.mSampleRate as u32,
        at_nanoseconds,
    })
}

#[cfg(test)]
#[allow(deprecated)]
pub(crate) fn duration_seconds(file: &Path) -> f64 {
    pooled(|| {
        // SAFETY: a property read on an asset of this file; the synchronous load holds this thread.
        let time = unsafe { open_asset(file).duration() };
        let (value, timescale) = (time.value, time.timescale);
        value as f64 / f64::from(timescale)
    })
}
