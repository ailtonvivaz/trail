//! What the codec asks of whoever draws a foldable on its 3D model.

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use image::RgbaImage;
use trail_daemon_services::{CaptureImageScene, CaptureMediaError, CaptureStyle, CaptureVideoSource, DaemonVideoCodec};

#[async_trait]
pub trait FoldPictureDrawing: Send + Sync {
    /// Whether a foldable of this hardware model has its own 3D model.
    fn has_model(&self, hardware_model: Option<&str>) -> bool;

    /// Whether this Mac can draw that model now.
    async fn can_draw(&self, hardware_model: Option<&str>) -> bool;

    /// The image on the scene's model, placed in `style`; `None` when it cannot be drawn.
    async fn framed_image(&self, scene: CaptureImageScene, style: CaptureStyle) -> Option<RgbaImage>;

    /// The video's first picture on its model, placed as a preview.
    async fn video_preview(&self, video: CaptureVideoSource) -> Option<RgbaImage>;

    /// Renders the video on its model to `file`. Dropping the future stops the export.
    async fn export_video(
        &self,
        video: CaptureVideoSource,
        style: CaptureStyle,
        codec: DaemonVideoCodec,
        file: &Path,
        progress: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> Result<(), CaptureMediaError>;
}
