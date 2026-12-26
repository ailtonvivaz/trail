//! A Capture's preview and exports: what is drawn from what, and where it is written. Decoding,
//! drawing and encoding are a [`CaptureMediaCodec`]'s.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use trail_base::this_host;

use async_trait::async_trait;
use image::RgbaImage;
use image::imageops::FilterType;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    DeviceFrameLayerRole, DeviceFrameMaskPolarity, DevicePosture, ScreenRect, ScreenVideoCaption, ScreenVideoSound,
    ScreenVideoStretch, VideoTimeMap,
};

use crate::daemon_capture_format::DaemonCaptureFormat;
use crate::daemon_capture_manifest::{
    DaemonCaptureAspect, DaemonCaptureColor, DaemonCaptureExport, DaemonCaptureExportOptions, DaemonCaptureFrameArt,
    DaemonCaptureKind, DaemonCaptureManifest, DaemonCapturePreview, DaemonCaptureVideo, DaemonCaptureView,
    DaemonVideoCodec,
};
use crate::daemon_capture_store::DaemonCaptureStore;

static LOG: Logger = Logger::new(Area::Daemon, "captures");

/// Why a Capture could not be drawn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CaptureMediaError {
    NoFrame,
    NotDrawn,
    UnframedFoldableVideo,
    /// The device's 3D model is not on this host, or the device has none; it never travels with a
    /// Capture.
    NoFoldModel,
    Other(TrailError),
}

impl CaptureMediaError {
    pub fn message(&self) -> &str {
        match self {
            Self::NoFrame => "The device's frame is not available for this Capture.",
            Self::NotDrawn => "The Capture could not be drawn.",
            Self::UnframedFoldableVideo => "A foldable's video exports only with its 3D device.",
            Self::NoFoldModel => {
                concat!(
                    "The device's 3D model is not on ",
                    this_host!(),
                    " (the iPhone Duo's ships with Xcode 27; an Android fold's \
                 art is its emulator skin, or Trail downloads it the first time the device is shown)."
                )
            }
            Self::Other(error) => &error.message,
        }
    }
}

impl From<CaptureMediaError> for TrailError {
    fn from(error: CaptureMediaError) -> Self {
        let reason = match error {
            CaptureMediaError::Other(error) => return error,
            CaptureMediaError::NoFoldModel => Some("fold_model_missing"),
            CaptureMediaError::NoFrame => Some("frame_missing"),
            CaptureMediaError::NotDrawn | CaptureMediaError::UnframedFoldableVideo => None,
        };
        match reason {
            Some(reason) => {
                TrailError::new(TrailErrorCode::CapabilityUnavailable, error.message()).detail("reason", reason)
            }
            None => TrailError::new(TrailErrorCode::Internal, error.message()),
        }
    }
}

/// How the picture is placed: what is behind the device, the shape, and the touches.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CaptureStyle {
    pub background: Option<DaemonCaptureColor>,
    /// `None`: the codec's own aspect.
    pub aspect: Option<DaemonCaptureAspect>,
    /// The margin around the device, as a share of the picture; `None`: the codec's own.
    pub padding: Option<f64>,
    pub shows_touches: bool,
    pub touch_color: Option<DaemonCaptureColor>,
}

impl CaptureStyle {
    /// A Capture's preview: the device alone, nearly filling the picture.
    pub const PREVIEW: Self =
        Self { background: None, aspect: None, padding: Some(0.03), shows_touches: false, touch_color: None };

    fn of(options: &DaemonCaptureExportOptions) -> Self {
        Self {
            background: options.background,
            aspect: Some(options.aspect),
            padding: None,
            shows_touches: options.touches,
            touch_color: Some(options.touch_color),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureShellRole {
    Underlay,
    Overlay,
    Mask,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CaptureShellLayer {
    pub role: CaptureShellRole,
    pub mask_shows_screen: bool,
    pub source_rect: ScreenRect,
    pub destination_rect: ScreenRect,
    pub data: Vec<u8>,
}

/// A device's 2D frame around its screen.
#[derive(Debug, Clone, PartialEq)]
pub struct CaptureShell {
    pub frame_width: i64,
    pub frame_height: i64,
    pub display_rect: ScreenRect,
    /// Top left, top right, bottom right, bottom left.
    pub corner_radii: [f64; 4],
    pub quarter_turns: i64,
    pub layers: Vec<CaptureShellLayer>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureFoldPanel {
    Cover,
    Inner,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CaptureFoldPose {
    pub hinge_angle: f64,
    /// A quaternion, x, y, z, w.
    pub rotation: [f32; 4],
    pub fold_turn_share: f64,
}

/// An image Capture as it is to be drawn.
#[derive(Debug, Clone, PartialEq)]
pub struct CaptureImageScene {
    pub screen_png: Vec<u8>,
    pub content_rotation: i64,
    /// The `DevicePhysicalOrientation` the device was held in.
    pub holding: Option<String>,
    pub fold_panel: Option<CaptureFoldPanel>,
    pub hinge_angle: Option<f64>,
    pub view: Option<CaptureFoldPose>,
    /// The hardware model of a foldable: which 3D device it is drawn on.
    pub fold_hardware_model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureVideoSegment {
    pub file: String,
    pub panel: String,
    pub start_milliseconds: u64,
    pub width: i64,
    pub height: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureVideoAudio {
    pub file: String,
    pub start_milliseconds: u64,
}

/// A video Capture as it is to be drawn. File names are relative to `folder`.
#[derive(Debug, Clone, PartialEq)]
pub struct CaptureVideoSource {
    pub folder: PathBuf,
    pub segments: Vec<CaptureVideoSegment>,
    pub timeline_file: String,
    pub duration_milliseconds: Option<u64>,
    pub fold_hardware_model: Option<String>,
    pub audio: Option<CaptureVideoAudio>,
    /// Drawn on the picture and carried as a subtitle track.
    pub captions: Vec<ScreenVideoCaption>,
    /// The still stretches cut or sped up; `None` plays as recorded.
    pub time_map: Option<VideoTimeMap>,
}

/// A single-display video to export without frame.
pub struct PlainVideoExport {
    pub capture_id: String,
    pub video: DaemonCaptureVideo,
    pub directory: PathBuf,
    pub codec: DaemonVideoCodec,
    /// A physical iPhone records its native portrait panel.
    pub rotate_by_held_orientation: bool,
    pub captions: Vec<ScreenVideoCaption>,
    pub time_map: Option<VideoTimeMap>,
    pub file: PathBuf,
    pub progress: Arc<dyn Fn(f64) + Send + Sync>,
}

/// One segment file read for its still stretches.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureStillnessSegment {
    pub file: PathBuf,
    pub panel: String,
    pub start_nanoseconds: u64,
}

/// Everything about a Capture that needs a media framework. An implementation decodes screen
/// PNGs and recorded segments, composes them inside the device's frame or 3D model and encodes
/// PNG, HEVC or H.264 (with the sound and a subtitle track).
#[async_trait]
pub trait CaptureMediaCodec: Send + Sync {
    /// Whether a foldable of this hardware model has its own 3D model.
    fn has_fold_model(&self, hardware_model: Option<&str>) -> bool;

    /// Whether this host can draw that 3D model now.
    async fn can_draw_fold(&self, hardware_model: Option<&str>) -> bool;

    /// The image in its device frame; `None` without what it needs (a 2D shell, or the 3D model).
    async fn framed_image(
        &self,
        scene: CaptureImageScene,
        shell: Option<CaptureShell>,
        style: CaptureStyle,
    ) -> Option<RgbaImage>;

    /// The video's first picture in its frame; `None` when it cannot be decoded or drawn.
    async fn video_preview(&self, video: CaptureVideoSource, shell: Option<CaptureShell>) -> Option<RgbaImage>;

    /// `image` with a dark capsule in its lower left: a play triangle and `length` (`m:ss`).
    fn video_badge(&self, image: &RgbaImage, length: Option<&str>) -> Option<RgbaImage>;

    /// Writes the image as PNG to `file`, framed or bare, and returns its size.
    async fn export_image(
        &self,
        scene: CaptureImageScene,
        shell: Option<CaptureShell>,
        framed: bool,
        style: CaptureStyle,
        file: &Path,
    ) -> Result<(i64, i64), CaptureMediaError>;

    /// Places an already drawn PNG in `style`, writes it to `file` and returns its size.
    async fn place_image(
        &self,
        png: Vec<u8>,
        style: CaptureStyle,
        file: &Path,
    ) -> Result<(i64, i64), CaptureMediaError>;

    /// Renders the video to `file`, reporting the fraction done.
    async fn export_framed_video(
        &self,
        video: CaptureVideoSource,
        shell: Option<CaptureShell>,
        style: CaptureStyle,
        codec: DaemonVideoCodec,
        file: &Path,
        progress: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> Result<(), CaptureMediaError>;

    /// Writes the video without frame: the screen upright, as the interface draws it.
    async fn export_plain_video(&self, export: PlainVideoExport) -> TrailResult<DaemonCaptureExport>;

    /// The size of a written video; `(0, 0)` when unreadable.
    async fn video_size(&self, file: &Path) -> (i64, i64);

    /// Where the picture of these files stood still and their sound was silent. Runs one video at
    /// a time.
    async fn still_stretches(
        &self,
        segments: Vec<CaptureStillnessSegment>,
        sound: Option<(PathBuf, u64)>,
        report: ScreenVideoSound,
        duration_nanoseconds: u64,
    ) -> TrailResult<Vec<ScreenVideoStretch>>;
}

/// Draws a Capture's preview and exports.
#[derive(Clone)]
pub struct DaemonCaptureMedia {
    codec: Arc<dyn CaptureMediaCodec>,
}

impl DaemonCaptureMedia {
    pub fn new(codec: Arc<dyn CaptureMediaCodec>) -> Self {
        Self { codec }
    }

    /// Draws the preview (the first picture as it will leave, full size) and its thumbnail into
    /// the package's `QuickLook/`; `None` when it could not be drawn.
    pub async fn draw_preview(&self, manifest: &DaemonCaptureManifest, folder: &Path) -> Option<DaemonCapturePreview> {
        let shell = DaemonCaptureStore::frame_art(manifest, folder).map(device_shell);
        let framed = shell.is_some();
        let image = match manifest.kind {
            DaemonCaptureKind::Image => {
                let scene = self.image_scene(manifest, folder)?;
                self.codec.framed_image(scene, shell, CaptureStyle::PREVIEW).await
            }
            DaemonCaptureKind::Video => {
                let video = self.video_source(manifest, folder, false)?;
                self.codec.video_preview(video, shell).await
            }
        };
        let Some((image, png)) = image.and_then(|image| encode_png(&image).map(|png| (image, png))) else {
            LOG.debug("Capture preview not drawn", &[("capture", LogValue::id(&manifest.id))]);
            return None;
        };
        // A video shows in Finder and Quick Look as a card: its first picture on white with ▶ and
        // its length. The clean picture (the poster) is what the app shows and copies.
        let is_video = manifest.kind == DaemonCaptureKind::Video;
        let card = is_video
            .then(|| {
                let duration = manifest.video.as_ref().and_then(|video| video.duration_nanoseconds);
                let length = duration.map(|duration| {
                    let seconds = duration / 1_000_000_000;
                    format!("{}:{:02}", seconds / 60, seconds % 60)
                });
                self.codec.video_badge(&on_white(&image), length.as_deref())
            })
            .flatten();
        let thumbnail = encode_png(&scaled(card.as_ref().unwrap_or(&image), DaemonCaptureFormat::THUMBNAIL_LONG_SIDE));
        let still = if is_video { DaemonCaptureFormat::POSTER_FILE } else { DaemonCaptureFormat::PREVIEW_FILE };
        let write = || -> std::io::Result<()> {
            crate::atomic_file::write_creating_folder(&folder.join(still), &png)?;
            if let Some(card) = card.as_ref().and_then(encode_png) {
                crate::atomic_file::write(&folder.join(DaemonCaptureFormat::PREVIEW_FILE), &card)?;
            }
            if let Some(thumbnail) = &thumbnail {
                crate::atomic_file::write(&folder.join(DaemonCaptureFormat::THUMBNAIL_FILE), thumbnail)?;
            }
            Ok(())
        };
        if let Err(error) = write() {
            LOG.debug(
                "Capture preview not written",
                &[("capture", LogValue::id(&manifest.id)), ("error.type", LogValue::error(&error))],
            );
            return None;
        }
        // A movie an earlier daemon made: Quick Look now shows the card.
        remove_if_present(&folder.join("QuickLook/Preview.mp4"), manifest);
        let look = if self.has_fold_model(manifest) {
            "fold3D"
        } else if framed {
            "framed2D"
        } else {
            "bare"
        };
        Some(DaemonCapturePreview {
            file: still.to_owned(),
            thumbnail: thumbnail.map(|_| DaemonCaptureFormat::THUMBNAIL_FILE.to_owned()),
            look: look.to_owned(),
            quick_look: card.map(|_| DaemonCaptureFormat::PREVIEW_FILE.to_owned()),
            revision: Some(DaemonCaptureFormat::PREVIEW_REVISION),
        })
    }

    /// An image, or a video in its device's frame, written to `file`.
    pub async fn export(
        &self,
        manifest: &DaemonCaptureManifest,
        folder: &Path,
        options: &DaemonCaptureExportOptions,
        time_map: Option<VideoTimeMap>,
        file: &Path,
        progress: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> TrailResult<DaemonCaptureExport> {
        let shell = DaemonCaptureStore::frame_art(manifest, folder).map(device_shell);
        let style = CaptureStyle::of(options);
        match manifest.kind {
            DaemonCaptureKind::Image => {
                let Some(scene) = self.image_scene(manifest, folder) else {
                    return Err(TrailError::new(TrailErrorCode::Internal, "The image's screen could not be read."));
                };
                // Without the 3D model the foldable leaves as its preview: the pose already drawn.
                let drawn_preview = options.framed
                    && scene.fold_panel.is_some()
                    && !self.codec.can_draw_fold(scene.fold_hardware_model.as_deref()).await;
                let (width, height) = if drawn_preview {
                    self.export_drawn_preview(manifest, folder, style, file).await?
                } else {
                    self.codec.export_image(scene, shell, options.framed, style, file).await?
                };
                Ok(export_of(manifest, file, width, height))
            }
            DaemonCaptureKind::Video => {
                let Some(mut video) = self.video_source(manifest, folder, options.captions) else {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "The video has no recorded frames to export.",
                    ));
                };
                video.time_map = time_map;
                let captions = !video.captions.is_empty();
                let duration = video
                    .time_map
                    .as_ref()
                    .map(VideoTimeMap::output_duration)
                    .or_else(|| manifest.video.as_ref().and_then(|video| video.duration_nanoseconds));
                let codec = options.video_codec(manifest);
                self.codec.export_framed_video(video, shell, style, codec, file, progress).await?;
                let (width, height) = self.codec.video_size(file).await;
                Ok(DaemonCaptureExport {
                    codec: Some(codec),
                    duration_nanoseconds: duration,
                    captions,
                    ..export_of(manifest, file, width, height)
                })
            }
        }
    }

    /// The preview a host with the model drew (`fold3D`), placed in the export's style.
    async fn export_drawn_preview(
        &self,
        manifest: &DaemonCaptureManifest,
        folder: &Path,
        style: CaptureStyle,
        file: &Path,
    ) -> Result<(i64, i64), CaptureMediaError> {
        let Some(preview) = manifest.preview.as_ref().filter(|preview| preview.look == "fold3D") else {
            return Err(CaptureMediaError::NoFoldModel);
        };
        let data = std::fs::read(folder.join(&preview.file)).map_err(|error| {
            LOG.debug(
                "Drawn preview unreadable",
                &[("capture", LogValue::id(&manifest.id)), ("error.type", LogValue::error(&error))],
            );
            CaptureMediaError::NoFoldModel
        })?;
        self.codec.place_image(data, style, file).await
    }

    fn image_scene(&self, manifest: &DaemonCaptureManifest, folder: &Path) -> Option<CaptureImageScene> {
        let image = manifest.image.as_ref()?;
        let geometry = manifest.screen.as_ref()?;
        let screen_png = match std::fs::read(folder.join(&image.file)) {
            Ok(png) => png,
            Err(_) => {
                LOG.debug("Image screen unreadable", &[("capture", LogValue::id(&manifest.id))]);
                return None;
            }
        };
        let display = geometry.display.as_ref();
        let fold_panel = manifest.device.foldable.then(|| {
            if display.and_then(|display| display.posture) == Some(DevicePosture::Folded) {
                CaptureFoldPanel::Cover
            } else {
                CaptureFoldPanel::Inner
            }
        });
        Some(CaptureImageScene {
            screen_png,
            content_rotation: display.map_or(0, |display| display.content_rotation),
            holding: geometry.device_physical_orientation.map(|orientation| orientation.as_str().to_owned()),
            fold_panel,
            hinge_angle: manifest.fold.as_ref().and_then(|fold| fold.hinge_angle_degrees),
            view: manifest.view.as_ref().and_then(fold_pose),
            fold_hardware_model: fold_hardware_model(manifest),
        })
    }

    /// Whether the Capture is of a foldable with its own 3D model.
    pub fn has_fold_model(&self, manifest: &DaemonCaptureManifest) -> bool {
        manifest.device.foldable && self.codec.has_fold_model(manifest.device.hardware_model.as_deref())
    }

    /// `captions`: draw the screen reader's speech and carry it as a subtitle track (an export
    /// asked for it).
    pub fn video_source(
        &self,
        manifest: &DaemonCaptureManifest,
        folder: &Path,
        captions: bool,
    ) -> Option<CaptureVideoSource> {
        let video = manifest.video.as_ref().filter(|video| !video.segments.is_empty())?;
        Some(CaptureVideoSource {
            folder: folder.to_path_buf(),
            segments: video
                .segments
                .iter()
                .map(|segment| CaptureVideoSegment {
                    file: segment.file.clone(),
                    panel: segment.panel.clone(),
                    start_milliseconds: segment.start_nanoseconds / 1_000_000,
                    width: segment.pixel_size.width,
                    height: segment.pixel_size.height,
                })
                .collect(),
            timeline_file: video.timeline.clone(),
            duration_milliseconds: video.duration_nanoseconds.map(|duration| duration / 1_000_000),
            fold_hardware_model: fold_hardware_model(manifest),
            audio: match &video.sound {
                ScreenVideoSound::Recorded(track) => Some(CaptureVideoAudio {
                    file: track.file.clone(),
                    start_milliseconds: track.start_nanoseconds / 1_000_000,
                }),
                _ => None,
            },
            captions: if captions { video.captions.clone().unwrap_or_default() } else { Vec::new() },
            time_map: None,
        })
    }
}

/// The hardware model a foldable Capture was taken on; `None` for a single-panel device.
fn fold_hardware_model(manifest: &DaemonCaptureManifest) -> Option<String> {
    manifest.device.hardware_model.clone().filter(|_| manifest.device.foldable)
}

fn fold_pose(view: &DaemonCaptureView) -> Option<CaptureFoldPose> {
    let &[x, y, z, w] = view.rotation.as_slice() else { return None };
    Some(CaptureFoldPose {
        hinge_angle: view.hinge_angle_degrees,
        rotation: [x as f32, y as f32, z as f32, w as f32],
        fold_turn_share: view.fold_turn_share,
    })
}

fn device_shell(frame: DaemonCaptureFrameArt) -> CaptureShell {
    let radii = frame.corner_radii;
    CaptureShell {
        frame_width: frame.frame_size.width,
        frame_height: frame.frame_size.height,
        display_rect: frame.display_rect,
        corner_radii: [radii.top_left, radii.top_right, radii.bottom_right, radii.bottom_left],
        quarter_turns: frame.content_rotation,
        layers: frame
            .layers
            .into_iter()
            .map(|layer| CaptureShellLayer {
                role: match layer.role {
                    DeviceFrameLayerRole::ShellUnderlay => CaptureShellRole::Underlay,
                    DeviceFrameLayerRole::ShellOverlay => CaptureShellRole::Overlay,
                    DeviceFrameLayerRole::DisplayMask => CaptureShellRole::Mask,
                },
                mask_shows_screen: layer.mask_polarity != Some(DeviceFrameMaskPolarity::OccludedAlpha),
                source_rect: layer.source_rect,
                destination_rect: layer.destination_rect,
                data: layer.png,
            })
            .collect(),
    }
}

fn export_of(manifest: &DaemonCaptureManifest, file: &Path, width: i64, height: i64) -> DaemonCaptureExport {
    DaemonCaptureExport {
        capture_id: manifest.id.clone(),
        kind: manifest.kind,
        file: file.to_path_buf(),
        width,
        height,
        byte_count: byte_count(file),
        codec: None,
        duration_nanoseconds: None,
        frames: None,
        captions: false,
        export_id: None,
    }
}

fn byte_count(file: &Path) -> u64 {
    std::fs::metadata(file).map(|metadata| metadata.len()).unwrap_or_else(|_| {
        let name = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
        LOG.debug("Export size unreadable", &[("file", LogValue::private(name))]);
        0
    })
}

fn remove_if_present(file: &Path, manifest: &DaemonCaptureManifest) {
    if !file.exists() {
        return;
    }
    if let Err(error) = std::fs::remove_file(file) {
        let name = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
        LOG.debug(
            "Stale preview file left",
            &[
                ("capture", LogValue::id(&manifest.id)),
                ("file", LogValue::private(name)),
                ("error.type", LogValue::error(&error)),
            ],
        );
    }
}

fn encode_png(image: &RgbaImage) -> Option<Vec<u8>> {
    let mut data = std::io::Cursor::new(Vec::new());
    match image.write_to(&mut data, image::ImageFormat::Png) {
        Ok(()) => Some(data.into_inner()),
        Err(error) => {
            LOG.debug("Picture not encoded", &[("error.type", LogValue::error(&error))]);
            None
        }
    }
}

/// `image` over white, as Finder and Quick Look show a video's card.
fn on_white(image: &RgbaImage) -> RgbaImage {
    let mut flat = image.clone();
    for pixel in flat.pixels_mut() {
        let alpha = u32::from(pixel[3]);
        for channel in 0..3 {
            pixel[channel] = ((u32::from(pixel[channel]) * alpha + 255 * (255 - alpha) + 127) / 255) as u8;
        }
        pixel[3] = 255;
    }
    flat
}

/// `image` shrunk so its longer side is at most `long_side`; as it is when already smaller.
fn scaled(image: &RgbaImage, long_side: u32) -> RgbaImage {
    let scale = (f64::from(long_side) / f64::from(image.width().max(image.height()))).min(1.0);
    if scale >= 1.0 {
        return image.clone();
    }
    let side = |length: u32| 1.max((f64::from(length) * scale).round() as u32);
    image::imageops::resize(image, side(image.width()), side(image.height()), FilterType::Lanczos3)
}
