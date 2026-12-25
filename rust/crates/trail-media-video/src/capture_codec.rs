//! Every picture a Capture leaves as: its preview (what a gallery shows: the first picture in the
//! device's frame, transparent around it) and its exports, framed or not.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use image::RgbaImage;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    CaptureImageScene, CaptureMediaCodec, CaptureMediaError, CaptureShell, CaptureStillnessSegment, CaptureStyle,
    CaptureVideoSource, DaemonCaptureExport, DaemonVideoCodec, PlainVideoExport, write_atomically,
};
use trail_logging::LogValue;
use trail_media_drawing::{CGSize, CaptureFrameRenderer, DeviceShellArt, Picture, VideoCaption, VideoTimeline};
use trail_media_sound::VideoFileStillness;
use trail_runtime::{ScreenVideoSound, ScreenVideoStretch};

use crate::export_queue::{self, Cancellation};
use crate::fold::FoldPictureDrawing;
use crate::native::{asset, check_media, framed, movie, pooled};
use crate::{LOG, byte_count};

/// Draws Captures with what this host has: the Mac's media frameworks, or the processor. A foldable
/// is drawn by `fold`; without one its model cannot be drawn.
#[derive(Clone, Default)]
pub struct HostCaptureCodec {
    fold: Option<Arc<dyn FoldPictureDrawing>>,
}

impl HostCaptureCodec {
    pub fn new(fold: Option<Arc<dyn FoldPictureDrawing>>) -> Self {
        Self { fold }
    }

    /// The fold drawer, when it has this model.
    fn fold_with_model(&self, hardware_model: Option<&str>) -> Option<&Arc<dyn FoldPictureDrawing>> {
        self.fold.as_ref().filter(|fold| fold.has_model(hardware_model))
    }
}

/// `work` on a thread of its own; `None` when it drew nothing.
async fn draw<T: Send + 'static>(work: impl FnOnce() -> Option<T> + Send + 'static) -> Option<T> {
    export_queue::on_own_thread(move |_| Ok(pooled(work)))
        .await
        .inspect_err(|error| LOG.debug("Capture drawing did not run", &[("error", LogValue::error(error))]))
        .ok()
        .flatten()
}

fn internal(message: impl Into<String>) -> CaptureMediaError {
    CaptureMediaError::Other(TrailError::new(TrailErrorCode::Internal, message))
}

/// Writes the picture as PNG to `file` and returns its size.
fn write_png(picture: &Picture, file: &Path) -> Result<(i64, i64), CaptureMediaError> {
    let png = picture.png().ok_or(CaptureMediaError::NotDrawn)?;
    write_atomically(file, &png).map_err(|error| internal(error.to_string()))?;
    Ok((picture.width() as i64, picture.height() as i64))
}

/// A foldable, or a video of more than one panel: it is drawn only on its 3D model.
fn is_foldable(video: &CaptureVideoSource) -> bool {
    VideoTimeline::read(&video.folder.join(&video.timeline_file)).foldable
        || video.segments.iter().any(|segment| Some(&segment.panel) != video.segments.first().map(|first| &first.panel))
}

/// The first picture of a single-display video, framed when the device has a shell.
fn preview(video: &CaptureVideoSource, shell: Option<&CaptureShell>) -> Option<Picture> {
    let segment = video.segments.iter().min_by_key(|segment| segment.start_milliseconds)?;
    let screen = framed::first_picture(video, segment)
        .inspect_err(|error| LOG.debug("Video preview not drawn", &[("error", LogValue::private(error))]))
        .ok()?;
    let size = CGSize { width: segment.width as f64, height: segment.height as f64 };
    let Some(art) = shell.and_then(|shell| DeviceShellArt::render(shell, size)) else {
        // No device shell (such as a physical Android without frame art): keep the bare screen so
        // the gallery and Quick Look still show the real first picture.
        return Some(screen);
    };
    let duration = video.duration_milliseconds.unwrap_or(0).saturating_mul(1_000_000);
    let timeline = VideoTimeline::read(&video.folder.join(&video.timeline_file));
    let renderer = CaptureFrameRenderer::new(&art, timeline, CaptureStyle::PREVIEW, duration, &[]);
    renderer.picture(Some(trail_media_drawing::ScreenSource::Image(&screen)), 0)
}

/// Writes a single-display video in its device frame.
fn export_in_shell(
    video: &CaptureVideoSource,
    shell: Option<&CaptureShell>,
    style: CaptureStyle,
    codec: DaemonVideoCodec,
    file: &Path,
    progress: &Arc<dyn Fn(f64) + Send + Sync>,
    cancellation: &Cancellation,
) -> Result<(), CaptureMediaError> {
    let art = shell
        .zip(video.segments.iter().min_by_key(|segment| segment.start_milliseconds))
        .and_then(|(shell, segment)| {
            let size = CGSize { width: segment.width as f64, height: segment.height as f64 };
            DeviceShellArt::render(shell, size)
        })
        .ok_or(CaptureMediaError::NoFrame)?;
    let Some(duration) = video.duration_milliseconds else { return Err(internal(movie::NO_MEDIA)) };
    let captions: Vec<VideoCaption> = video.captions.iter().map(VideoCaption::from).collect();
    let timeline = VideoTimeline::read(&video.folder.join(&video.timeline_file));
    let canvas = CaptureFrameRenderer::canvas_size(&art, &timeline, &style, duration.saturating_mul(1_000_000));
    #[cfg(not(target_os = "macos"))]
    let canvas = framed::video_canvas(canvas);
    let renderer = CaptureFrameRenderer::with_canvas(&art, timeline, style, canvas, &captions);
    framed::export(video, renderer, codec, file, progress, cancellation).map_err(|reason| {
        if reason == movie::NO_MEDIA { internal(reason) } else { internal(format!("The export failed: {reason}")) }
    })?;
    LOG.debug("Video exported in its frame", &[("bytes", LogValue::public(byte_count(file)))]);
    Ok(())
}

#[async_trait]
impl CaptureMediaCodec for HostCaptureCodec {
    fn has_fold_model(&self, hardware_model: Option<&str>) -> bool {
        self.fold_with_model(hardware_model).is_some()
    }

    async fn can_draw_fold(&self, hardware_model: Option<&str>) -> bool {
        match &self.fold {
            Some(fold) => fold.can_draw(hardware_model).await,
            None => false,
        }
    }

    async fn framed_image(
        &self,
        scene: CaptureImageScene,
        shell: Option<CaptureShell>,
        style: CaptureStyle,
    ) -> Option<RgbaImage> {
        if scene.fold_panel.is_some() {
            // A foldable without its own model is never drawn on another's.
            let fold = self.fold_with_model(scene.fold_hardware_model.as_deref())?;
            return fold.framed_image(scene, style).await;
        }
        let shell = shell?;
        draw(move || trail_media_drawing::framed_still(&scene, &shell, style)?.rgba()).await
    }

    async fn video_preview(&self, video: CaptureVideoSource, shell: Option<CaptureShell>) -> Option<RgbaImage> {
        let read = video.clone();
        if draw(move || Some(is_foldable(&read))).await? {
            let fold = self.fold_with_model(video.fold_hardware_model.as_deref())?;
            return fold.video_preview(video).await;
        }
        draw(move || preview(&video, shell.as_ref())?.rgba()).await
    }

    fn video_badge(&self, image: &RgbaImage, length: Option<&str>) -> Option<RgbaImage> {
        pooled(|| trail_media_drawing::video_badge(image, length))
    }

    async fn export_image(
        &self,
        scene: CaptureImageScene,
        shell: Option<CaptureShell>,
        framed: bool,
        style: CaptureStyle,
        file: &Path,
    ) -> Result<(i64, i64), CaptureMediaError> {
        let drawn = if framed {
            if scene.fold_panel.is_some() {
                if !self.has_fold_model(scene.fold_hardware_model.as_deref()) {
                    return Err(CaptureMediaError::NoFoldModel);
                }
            } else if shell.is_none() {
                return Err(CaptureMediaError::NoFrame);
            }
            Some(self.framed_image(scene.clone(), shell, style).await.ok_or(CaptureMediaError::NotDrawn)?)
        } else {
            None
        };
        let file = file.to_path_buf();
        export_queue::on_own_thread(move |_| {
            Ok(pooled(|| {
                let picture = match &drawn {
                    Some(image) => Picture::from_rgba(image),
                    None => Picture::decode(&scene.screen_png),
                };
                write_png(&picture.ok_or(CaptureMediaError::NotDrawn)?, &file)
            }))
        })
        .await
        .map_err(CaptureMediaError::Other)?
    }

    async fn place_image(
        &self,
        png: Vec<u8>,
        style: CaptureStyle,
        file: &Path,
    ) -> Result<(i64, i64), CaptureMediaError> {
        let file = file.to_path_buf();
        export_queue::on_own_thread(move |_| {
            Ok(pooled(|| {
                let placed = Picture::decode(&png).and_then(|device| trail_media_drawing::place(&device, style));
                write_png(&placed.ok_or(CaptureMediaError::NotDrawn)?, &file)
            }))
        })
        .await
        .map_err(CaptureMediaError::Other)?
    }

    async fn export_framed_video(
        &self,
        video: CaptureVideoSource,
        shell: Option<CaptureShell>,
        style: CaptureStyle,
        codec: DaemonVideoCodec,
        file: &Path,
        progress: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> Result<(), CaptureMediaError> {
        let read = video.clone();
        let foldable =
            export_queue::on_own_thread(move |_| Ok(is_foldable(&read))).await.map_err(CaptureMediaError::Other)?;
        if foldable {
            let model = video.fold_hardware_model.as_deref();
            let fold = self.fold_with_model(model).ok_or(CaptureMediaError::NoFoldModel)?;
            if !fold.can_draw(model).await {
                return Err(CaptureMediaError::NoFoldModel);
            }
            return fold.export_video(video, style, codec, file, progress).await;
        }
        let file = file.to_path_buf();
        export_queue::run(move |cancellation| {
            check_media(codec, video.segments.iter().map(|segment| video.folder.join(&segment.file)))?;
            Ok(pooled(|| export_in_shell(&video, shell.as_ref(), style, codec, &file, &progress, &cancellation)))
        })
        .await
        .map_err(CaptureMediaError::Other)?
    }

    async fn export_plain_video(&self, export: PlainVideoExport) -> TrailResult<DaemonCaptureExport> {
        crate::plain_exporter::export(export).await
    }

    async fn video_size(&self, file: &Path) -> (i64, i64) {
        let path: PathBuf = file.to_path_buf();
        draw(move || asset::video_size(&path)).await.unwrap_or_else(|| {
            LOG.debug("Export video size unreadable", &[("file", LogValue::private(file.display()))]);
            (0, 0)
        })
    }

    async fn still_stretches(
        &self,
        segments: Vec<CaptureStillnessSegment>,
        sound: Option<(PathBuf, u64)>,
        report: ScreenVideoSound,
        duration_nanoseconds: u64,
    ) -> TrailResult<Vec<ScreenVideoStretch>> {
        VideoFileStillness::stretches(segments, sound, report, duration_nanoseconds).await
    }
}
