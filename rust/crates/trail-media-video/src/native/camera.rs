//! The media framework work of an Android Camera video: the fitted copy and its first picture.

use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use objc2::runtime::ProtocolObject;
use objc2_av_foundation::{
    AVAsset, AVAssetExportPresetHighestQuality, AVAssetExportSession, AVAssetExportSessionStatus,
    AVAssetImageGenerator, AVFileTypeMPEG4, AVMediaTypeVideo, AVMutableComposition, AVMutableVideoComposition,
    AVMutableVideoCompositionInstruction, AVMutableVideoCompositionLayerInstruction,
    AVVideoCompositionLayerInstruction,
};
use objc2_core_foundation::{CGAffineTransform, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextGetData, CGColor, CGColorSpace, CGContext, CGImage, CGImageAlphaInfo,
    CGInterpolationQuality, kCGColorSpaceSRGB,
};
use objc2_foundation::NSArray;
use trail_android_tools::{AndroidCameraAffine, AndroidCameraCanvas, AndroidCameraVideoPlacement};
use trail_tools::CameraSourceFit;

use super::asset;
use super::foundation::{error_text, file_url};
use super::time;
use crate::export_queue::Cancellation;

pub(crate) enum CameraVideoFailure {
    InvalidSource(&'static str),
    Export(String),
}

fn export(reason: impl Into<String>) -> CameraVideoFailure {
    CameraVideoFailure::Export(reason.into())
}

#[allow(deprecated)]
pub(crate) fn compose(
    source: &Path,
    destination: &Path,
    canvas: AndroidCameraCanvas,
    fit: CameraSourceFit,
    cancellation: &Cancellation,
) -> Result<(), CameraVideoFailure> {
    let not_video = || CameraVideoFailure::InvalidSource("source_is_not_video");
    let asset = asset::open(source);
    // SAFETY: the asset is alive; this thread may wait for its tracks.
    let Some(track) = asset::tracks(&asset, unsafe { AVMediaTypeVideo }).into_iter().next() else {
        // SAFETY: as above.
        return Err(if unsafe { asset.isReadable() } {
            CameraVideoFailure::InvalidSource("source_has_no_video")
        } else {
            not_video()
        });
    };
    // SAFETY: the asset and its track are alive.
    let (duration, natural, preferred, frame_duration) =
        unsafe { (asset.duration(), track.naturalSize(), track.preferredTransform(), track.minFrameDuration()) };
    if !(natural.width > 0.0 && natural.height > 0.0 && time::seconds(duration) > 0.0) {
        return Err(CameraVideoFailure::InvalidSource("source_has_no_video"));
    }

    // SAFETY: a new composition, its track and the source track are alive throughout.
    let composition = unsafe { AVMutableComposition::composition() };
    // SAFETY: as above.
    let composed = unsafe {
        composition.addMutableTrackWithMediaType_preferredTrackID(AVMediaTypeVideo.ok_or_else(not_video)?, 0)
    }
    .ok_or_else(|| export("composition_track"))?;
    let range = time::range(time::zero(), duration);
    // SAFETY: as above.
    unsafe { composed.insertTimeRange_ofTrack_atTime_error(range, &track, time::zero()) }.map_err(|_| not_video())?;

    let placement = AndroidCameraVideoPlacement::new(
        natural.width,
        natural.height,
        AndroidCameraAffine {
            a: preferred.a,
            b: preferred.b,
            c: preferred.c,
            d: preferred.d,
            tx: preferred.tx,
            ty: preferred.ty,
        },
        canvas,
        fit,
    );
    let transform = placement.transform;
    let crop = placement.source_crop;
    // The composition takes only an RGB background (a gray color is ignored, leaving black).
    let level = f64::from(canvas.background.component()) / 255.0;
    let background = CGColor::new_srgb(level, level, level, 1.0);
    let frame_duration = if time::is_valid(frame_duration) && time::seconds(frame_duration) > 0.0 {
        frame_duration
    } else {
        time::time(1, 30)
    };
    // SAFETY: the layer, the instruction and the composition are new objects configured before use.
    let video_composition = unsafe {
        let layer =
            AVMutableVideoCompositionLayerInstruction::videoCompositionLayerInstructionWithAssetTrack(&composed);
        layer.setTransform_atTime(
            CGAffineTransform {
                a: transform.a,
                b: transform.b,
                c: transform.c,
                d: transform.d,
                tx: transform.tx,
                ty: transform.ty,
            },
            time::zero(),
        );
        layer.setCropRectangle_atTime(
            CGRect::new(CGPoint::new(crop.x, crop.y), CGSize::new(crop.width, crop.height)),
            time::zero(),
        );
        let instruction = AVMutableVideoCompositionInstruction::videoCompositionInstruction();
        instruction.setBackgroundColor(Some(&background));
        let layer: &AVVideoCompositionLayerInstruction = &layer;
        instruction.setLayerInstructions(&NSArray::from_slice(&[layer]));
        instruction.setTimeRange(range);
        let video_composition = AVMutableVideoComposition::videoComposition();
        video_composition.setFrameDuration(frame_duration);
        video_composition.setRenderSize(CGSize::new(canvas.width as f64, canvas.height as f64));
        video_composition.setInstructions(&NSArray::from_slice(&[ProtocolObject::from_ref(&*instruction)]));
        video_composition
    };

    let asset_view: &AVAsset = &composition;
    // SAFETY: the composition is alive.
    let session = unsafe {
        AVAssetExportSession::exportSessionWithAsset_presetName(asset_view, AVAssetExportPresetHighestQuality)
    }
    .ok_or_else(|| export("export_session"))?;
    if destination.exists() {
        std::fs::remove_file(destination).map_err(|error| export(error.to_string()))?;
    }
    let (finished, done) = mpsc::channel::<()>();
    let handler = RcBlock::new(move || {
        // The receiver is gone only when the export was abandoned.
        let _ = finished.send(());
    });
    // SAFETY: the session is configured before it starts, and keeps the handler.
    unsafe {
        session.setVideoComposition(Some(&video_composition));
        session.setShouldOptimizeForNetworkUse(false);
        session.setOutputURL(Some(&file_url(destination)));
        session.setOutputFileType(AVFileTypeMPEG4);
        session.exportAsynchronouslyWithCompletionHandler(&handler);
    }
    loop {
        match done.recv_timeout(Duration::from_millis(50)) {
            Ok(()) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) if cancellation.is_cancelled() => {
                // SAFETY: the session is alive.
                unsafe { session.cancelExport() };
                return Err(export("cancelled"));
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }
    // SAFETY: the session is alive.
    match unsafe { session.status() } {
        AVAssetExportSessionStatus::Completed => Ok(()),
        // SAFETY: as above.
        _ => Err(export(error_text(unsafe { session.error() }))),
    }
}

/// The video's first picture filling a `canvas`-sized frame, center-cropped: RGB rows.
#[allow(deprecated)]
pub(crate) fn poster(video: &Path, canvas: AndroidCameraCanvas) -> Result<Vec<u8>, CameraVideoFailure> {
    let asset = asset::open(video);
    // SAFETY: the generator is new and configured before it is asked for a picture.
    let image = unsafe {
        let generator = AVAssetImageGenerator::assetImageGeneratorWithAsset(&asset);
        generator.setAppliesPreferredTrackTransform(true);
        generator.setRequestedTimeToleranceBefore(time::zero());
        generator.setRequestedTimeToleranceAfter(time::positive_infinity());
        generator.copyCGImageAtTime_actualTime_error(time::zero(), std::ptr::null_mut())
    }
    .map_err(|_| CameraVideoFailure::InvalidSource("source_is_not_video"))?;

    let (width, height) = (canvas.width.max(1) as usize, canvas.height.max(1) as usize);
    // SAFETY: a constant string the framework exports for the life of the process.
    let space = CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB })).ok_or_else(|| export("poster_context"))?;
    // SAFETY: Core Graphics allocates the bytes, four a pixel.
    let context = unsafe {
        CGBitmapContextCreate(
            std::ptr::null_mut(),
            width,
            height,
            8,
            width * 4,
            Some(&space),
            CGImageAlphaInfo::NoneSkipLast.0,
        )
    }
    .ok_or_else(|| export("poster_context"))?;
    // The Emulator's frame: the picture scaled to fill it, centered, the excess cropped.
    let (image_width, image_height) =
        (CGImage::width(Some(&image)).max(1) as f64, CGImage::height(Some(&image)).max(1) as f64);
    let scale = (width as f64 / image_width).max(height as f64 / image_height);
    let drawn = CGSize::new(image_width * scale, image_height * scale);
    CGContext::set_interpolation_quality(Some(&context), CGInterpolationQuality::High);
    CGContext::draw_image(
        Some(&context),
        CGRect::new(CGPoint::new((width as f64 - drawn.width) / 2.0, (height as f64 - drawn.height) / 2.0), drawn),
        Some(&image),
    );
    let data = CGBitmapContextGetData(Some(&context)).cast::<u8>();
    if data.is_null() {
        return Err(export("poster_image"));
    }
    // SAFETY: the context holds `height` rows of `width × 4` bytes and lives past this read.
    let pixels = unsafe { std::slice::from_raw_parts(data, width * height * 4) };
    Ok(pixels.chunks_exact(4).flat_map(|pixel| [pixel[0], pixel[1], pixel[2]]).collect())
}
