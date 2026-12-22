//! The Android Camera's video source, prepared by the Mac's media frameworks.

use std::path::Path;

use async_trait::async_trait;
use image::{ImageFormat, RgbImage};
use trail_android_tools::{
    AndroidCameraCanvas, AndroidCameraVideoPreparing, android_camera_video_export_failed,
    android_camera_video_invalid_source,
};
use trail_base::{TrailError, TrailResult};
use trail_tools::CameraSourceFit;

use crate::native::camera::{self, CameraVideoFailure};
use crate::native::pooled;

#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidCameraVideoComposer;

fn failure(path: &Path, failure: CameraVideoFailure) -> TrailError {
    match failure {
        CameraVideoFailure::InvalidSource(reason) => {
            android_camera_video_invalid_source(&path.to_string_lossy(), reason)
        }
        CameraVideoFailure::Export(reason) => android_camera_video_export_failed(&reason),
    }
}

#[async_trait]
impl AndroidCameraVideoPreparing for AndroidCameraVideoComposer {
    async fn compose(
        &self,
        source: &Path,
        destination: &Path,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) -> TrailResult<()> {
        let (source, destination) = (source.to_path_buf(), destination.to_path_buf());
        crate::export_queue::on_own_thread(move |cancellation| {
            pooled(|| camera::compose(&source, &destination, canvas, fit, &cancellation))
                .map_err(|error| failure(&source, error))
        })
        .await
    }

    async fn poster_png(&self, video: &Path, canvas: AndroidCameraCanvas) -> TrailResult<Vec<u8>> {
        let video = video.to_path_buf();
        crate::export_queue::on_own_thread(move |_| {
            let pixels = pooled(|| camera::poster(&video, canvas)).map_err(|error| failure(&video, error))?;
            let encoder_failed = || android_camera_video_export_failed("poster_encoder");
            let image =
                RgbImage::from_raw(canvas.width as u32, canvas.height as u32, pixels).ok_or_else(encoder_failed)?;
            let mut data = std::io::Cursor::new(Vec::new());
            image.write_to(&mut data, ImageFormat::Png).map_err(|_| encoder_failed())?;
            Ok(data.into_inner())
        })
        .await
    }
}
