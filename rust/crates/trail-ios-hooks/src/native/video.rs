//! Reading a video file frame by frame through AVFoundation.

use std::path::Path;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_av_foundation::{
    AVAsset, AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetTrack, AVMediaTypeVideo, AVURLAsset,
};
use objc2_core_foundation::CFRetained;
use objc2_core_video::{CVPixelBuffer, kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_32BGRA};
use objc2_foundation::{NSDictionary, NSNumber, NSString, NSURL};
use trail_ios_toolchain::native::pooled;

use crate::camera_runtime_error::IosCameraRuntimeError;

/// One decoded frame and when the file shows it.
pub struct VideoSample {
    pub presentation_seconds: f64,
    pub pixel_buffer: Option<CFRetained<CVPixelBuffer>>,
}

fn first_video_track(path: &Path) -> Option<(Retained<AVURLAsset>, Retained<AVAssetTrack>)> {
    let url = NSURL::from_file_path(path)?;
    // SAFETY: a file URL and no options; a constant of AVFoundation.
    let (asset, video) = unsafe { (AVURLAsset::URLAssetWithURL_options(&url, None), AVMediaTypeVideo?) };
    // The synchronous read blocks while the file loads, which is what the callers' threads are for.
    // SAFETY: the asset is live.
    #[allow(deprecated)]
    let tracks = unsafe { asset.tracksWithMediaType(video) };
    let track = tracks.firstObject()?;
    Some((asset, track))
}

pub fn has_video_track(path: &Path) -> bool {
    pooled(|| first_video_track(path).is_some())
}

/// A reader that yields one video file's frames as BGRA. It stays on the thread that opened it.
pub struct VideoReader {
    reader: Retained<AVAssetReader>,
    output: Retained<AVAssetReaderTrackOutput>,
}

impl VideoReader {
    pub fn open(path: &Path) -> Result<Self, IosCameraRuntimeError> {
        pooled(|| {
            let (asset, track) = first_video_track(path)
                .ok_or_else(|| IosCameraRuntimeError::InvalidSource(format!("No video track in {}", path.display())))?;
            let asset: &AVAsset = &asset;
            // SAFETY: the asset is live.
            let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(asset) }
                .map_err(|error| IosCameraRuntimeError::ProducerFailed(error.localizedDescription().to_string()))?;
            // SAFETY: CoreVideo's key is a `CFString`, which is toll-free bridged to `NSString`.
            let key: &NSString = unsafe { &*std::ptr::from_ref(kCVPixelBufferPixelFormatTypeKey).cast::<NSString>() };
            let format = NSNumber::new_u32(kCVPixelFormatType_32BGRA);
            let format: &AnyObject = format.as_ref();
            let settings = NSDictionary::from_slices(&[key], &[format]);
            // SAFETY: the settings hold a pixel format key with a number, as documented.
            let output = unsafe {
                AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&track, Some(&settings))
            };
            // SAFETY: the output and reader are live and not yet reading.
            unsafe {
                output.setAlwaysCopiesSampleData(false);
                if !reader.canAddOutput(&output) {
                    return Err(IosCameraRuntimeError::ProducerFailed("Video reader rejected BGRA output".to_owned()));
                }
                reader.addOutput(&output);
                if !reader.startReading() {
                    let message = reader.error().map_or_else(
                        || "Could not start video reader".to_owned(),
                        |error| error.localizedDescription().to_string(),
                    );
                    return Err(IosCameraRuntimeError::ProducerFailed(message));
                }
            }
            Ok(Self { reader, output })
        })
    }

    pub fn next_sample(&mut self) -> Option<VideoSample> {
        pooled(|| {
            // SAFETY: the output belongs to a reader that started.
            let sample = unsafe { self.output.copyNextSampleBuffer() }?;
            // SAFETY: the sample is live.
            let (seconds, buffer) = unsafe { (sample.presentation_time_stamp().seconds(), sample.image_buffer()) };
            Some(VideoSample { presentation_seconds: seconds, pixel_buffer: buffer })
        })
    }

    /// Why reading stopped, when it stopped on a failure rather than at the end of the file.
    pub fn failure(&self) -> Option<String> {
        pooled(|| {
            // SAFETY: the reader is live.
            unsafe {
                (self.reader.status() == AVAssetReaderStatus::Failed).then(|| {
                    self.reader.error().map_or_else(
                        || "Video reader failed".to_owned(),
                        |error| error.localizedDescription().to_string(),
                    )
                })
            }
        })
    }
}

impl Drop for VideoReader {
    fn drop(&mut self) {
        // SAFETY: cancelling is allowed in any state.
        pooled(|| unsafe { self.reader.cancelReading() });
    }
}
