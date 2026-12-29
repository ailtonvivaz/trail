//! What a Capture is, inside its package (`manifest.json`, format version 1), and as clients see it.

use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use trail_runtime::{
    DeviceFrameCornerRadii, DeviceFrameLayerRole, DeviceFrameMaskPolarity, ScreenGeometry, ScreenPixelSize, ScreenRect,
    ScreenVideoCaption, ScreenVideoSegment, ScreenVideoSound, ScreenVideoStretch, StillStretchHandling,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DaemonCaptureKind {
    Image,
    Video,
}

impl DaemonCaptureKind {
    pub const ALL: [Self; 2] = [Self::Image, Self::Video];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Image => "image",
            Self::Video => "video",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A foldable's 3D view as a client drew it: the hinge, the model's rotation (x, y, z, w) and the
/// share of the fold that turns the whole model, exactly as drawn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureView {
    pub hinge_angle_degrees: f64,
    pub rotation: Vec<f64>,
    pub fold_turn_share: f64,
}

/// A device's frame artwork as resolved when a Capture began, with its images, so the Capture
/// draws the same later on a Mac without that device.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonCaptureFrameArt {
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    pub content_rotation: i64,
    pub layers: Vec<DaemonCaptureFrameArtLayer>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonCaptureFrameArtLayer {
    pub role: DeviceFrameLayerRole,
    pub mask_polarity: Option<DeviceFrameMaskPolarity>,
    pub source_rect: ScreenRect,
    pub destination_rect: ScreenRect,
    pub png: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureManifest {
    pub format_version: i64,
    pub writer: DaemonCaptureWriter,
    pub id: String,
    pub kind: DaemonCaptureKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(with = "crate::dates::milliseconds")]
    pub created_at: SystemTime,
    pub device: DaemonCaptureDevice,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<DaemonCaptureApplication>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenGeometry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<DaemonCaptureImage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video: Option<DaemonCaptureVideo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fold: Option<DaemonCaptureFold>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub view: Option<DaemonCaptureView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame: Option<DaemonCaptureFrame>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview: Option<DaemonCapturePreview>,
}

impl DaemonCaptureManifest {
    /// The name a copy of the Capture takes: its title, else the app and the device, never a date.
    pub fn display_name(&self) -> String {
        let app = self.app.as_ref().and_then(|app| app.name.as_deref());
        let device = self.device.name.as_deref();
        let base = match (self.title.as_deref().filter(|title| !title.is_empty()), app, device) {
            (Some(title), _, _) => title.to_owned(),
            (None, Some(app), Some(device)) => format!("{app} \u{2013} {device}"),
            (None, app, device) => app.or(device).unwrap_or("Capture").to_owned(),
        };
        base.replace(['/', ':'], "-")
    }
}

/// The Trail that wrote the package; for messages and diagnosis, never to decide whether it opens.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonCaptureWriter {
    pub name: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

impl DaemonCaptureWriter {
    pub fn current() -> Self {
        Self { name: "Trail".into(), version: env!("CARGO_PKG_VERSION").into(), build: None }
    }
}

/// The device as it was: what it is, readable on any Mac. `id` is this host's handle for it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureDevice {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub platform: String,
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<String>,
    pub foldable: bool,
    /// The hardware model (`DeviceDescriptor.hardware_model`): which 3D model a foldable's
    /// pictures are drawn on. Absent in packages written before it was kept, or when unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonCaptureApplication {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureImage {
    pub file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_stop: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub viewport_height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fixed_top_height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fixed_bottom_height: Option<u32>,
}

impl DaemonCaptureImage {
    pub const FILENAME: &'static str = "screen.png";
}

/// What the device reported about its fold when an image was taken.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureFold {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hinge_angle_degrees: Option<f64>,
}

/// The 2D frame kept with the Capture: geometry here, artwork in `frame/`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureFrame {
    pub size: ScreenPixelSize,
    pub screen_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    pub content_rotation: i64,
    pub layers: Vec<DaemonCaptureFrameLayer>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureFrameLayer {
    /// A `DeviceFrameLayerRole`; one this reader does not know is left out when drawing.
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mask_polarity: Option<String>,
    pub file: String,
    pub source: ScreenRect,
    pub destination: ScreenRect,
}

/// The first picture as it will leave, at full size, and its thumbnail. `look` tells a reader
/// that cannot draw the 3D model what the picture already holds: `framed2D`, `fold3D` or `bare`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCapturePreview {
    pub file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail: Option<String>,
    pub look: String,
    /// What Quick Look shows when it is not `file`: a video's card (first picture on white, with
    /// ▶ and its length).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quick_look: Option<String>,
    /// `DaemonCaptureFormat::PREVIEW_REVISION` when drawn; absent = drawn before revisions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision: Option<i64>,
}

/// A stretch without pictures: the device's connection or its screen stream was lost there.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureInterruption {
    pub start_nanoseconds: u64,
    /// Until the pictures came back; `None` when they did not and the video ended there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_nanoseconds: Option<u64>,
    /// A `TrailErrorCode`.
    pub code: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonCaptureVideo {
    pub timeline: String,
    /// `None` while recording, or when the video ended before it was stopped.
    #[serde(default, with = "crate::dates::optional_milliseconds", skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<SystemTime>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_nanoseconds: Option<u64>,
    pub segments: Vec<ScreenVideoSegment>,
    /// The device's sound; a manifest without it is `Off`.
    #[serde(default, deserialize_with = "crate::text::null_as_default")]
    pub sound: ScreenVideoSound,
    /// What the screen reader said during the recording (`ScreenVideoCaptions`, read from the
    /// timeline at the stop); absent when it said nothing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub captions: Option<Vec<ScreenVideoCaption>>,
    /// In order; `None` when nothing was lost.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interruptions: Option<Vec<DaemonCaptureInterruption>>,
    /// Where the picture stood still and the sound was silent (`StillStretches`), in order: found
    /// while recording, or read from the files once for a video recorded without it. `None` until
    /// known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub still_stretches: Option<Vec<ScreenVideoStretch>>,
}

impl DaemonCaptureVideo {
    /// A video that has only begun.
    pub fn new(timeline: impl Into<String>) -> Self {
        Self {
            timeline: timeline.into(),
            ended_at: None,
            duration_nanoseconds: None,
            segments: Vec::new(),
            sound: ScreenVideoSound::Off,
            captions: None,
            interruptions: None,
            still_stretches: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonCapturePhase {
    Recording,
    Ready,
    Interrupted,
}

impl DaemonCapturePhase {
    pub const ALL: [Self; 3] = [Self::Recording, Self::Ready, Self::Interrupted];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Recording => "recording",
            Self::Ready => "ready",
            Self::Interrupted => "interrupted",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A Capture as clients see it: a video the daemon still records is `Recording`; one with no end is
/// `Interrupted`: its device did not come back (`DaemonCaptureVideo::interruptions` says so), or
/// its daemon went away (its files are readable up to the last fragment and timeline line written).
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonCaptureStatus {
    pub manifest: DaemonCaptureManifest,
    pub phase: DaemonCapturePhase,
    pub directory: PathBuf,
    pub exports: Option<Vec<crate::daemon_capture_exports::DaemonCaptureExportStatus>>,
}

impl DaemonCaptureStatus {
    /// A Capture at rest: no daemon records it.
    pub fn resting(manifest: DaemonCaptureManifest, directory: impl AsRef<Path>) -> Self {
        let unfinished = manifest.kind == DaemonCaptureKind::Video
            && manifest.video.as_ref().and_then(|video| video.ended_at).is_none();
        let phase = if unfinished { DaemonCapturePhase::Interrupted } else { DaemonCapturePhase::Ready };
        Self::new(manifest, phase, directory)
    }

    pub fn new(manifest: DaemonCaptureManifest, phase: DaemonCapturePhase, directory: impl AsRef<Path>) -> Self {
        Self { manifest, phase, directory: directory.as_ref().to_path_buf(), exports: None }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DaemonVideoCodec {
    Hevc,
    H264,
}

impl DaemonVideoCodec {
    pub const ALL: [Self; 2] = [Self::Hevc, Self::H264];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Hevc => "hevc",
            Self::H264 => "h264",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A Capture written out: its file and what it holds.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DaemonCaptureExport {
    #[serde(rename = "captureID")]
    pub capture_id: String,
    pub kind: DaemonCaptureKind,
    #[serde(with = "crate::file_url")]
    pub file: PathBuf,
    pub width: i64,
    pub height: i64,
    #[serde(rename = "byteCount")]
    pub byte_count: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub codec: Option<DaemonVideoCodec>,
    #[serde(rename = "durationNanoseconds", default, skip_serializing_if = "Option::is_none")]
    pub duration_nanoseconds: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frames: Option<u64>,
    /// True when the video carries the screen reader's speech as a subtitle track.
    pub captions: bool,
    #[serde(rename = "exportID", default, skip_serializing_if = "Option::is_none")]
    pub export_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonCaptureAspect {
    Square,
    Portrait,
    FourByFive,
    Landscape,
}

impl DaemonCaptureAspect {
    pub const ALL: [Self; 4] = [Self::Square, Self::Portrait, Self::FourByFive, Self::Landscape];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Square => "square",
            Self::Portrait => "portrait",
            Self::FourByFive => "fourByFive",
            Self::Landscape => "landscape",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DaemonCaptureColor {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
}

/// How a Capture leaves: in its device's frame or as the bare screen, and the frame's look.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DaemonCaptureExportOptions {
    pub framed: bool,
    /// `None`: nothing behind the device (images only).
    pub background: Option<DaemonCaptureColor>,
    pub aspect: DaemonCaptureAspect,
    pub touches: bool,
    pub touch_color: DaemonCaptureColor,
    /// `None`: the one `video_codec` picks.
    pub codec: Option<DaemonVideoCodec>,
    /// A video's screen reader speech, drawn on the picture and as a subtitle track.
    pub captions: bool,
    /// What a video's still stretches become (`StillStretches`). `None`: skipped, when they can be
    /// found.
    pub pauses: Option<StillStretchHandling>,
}

impl Default for DaemonCaptureExportOptions {
    fn default() -> Self {
        Self {
            framed: true,
            background: Some(DaemonCaptureColor { red: 0.96, green: 0.96, blue: 0.97 }),
            aspect: DaemonCaptureAspect::Square,
            touches: true,
            touch_color: DaemonCaptureColor { red: 0.0, green: 0.48, blue: 1.0 },
            codec: None,
            captions: true,
            pauses: None,
        }
    }
}

impl DaemonCaptureExportOptions {
    /// As `manifest` can leave: a device with no frame (a phone nobody publishes the art of) is
    /// exported as the bare screen. A foldable is drawn on its 3D model, which it never keeps.
    pub fn for_capture(self, manifest: &DaemonCaptureManifest) -> Self {
        Self { framed: self.framed && (manifest.frame.is_some() || manifest.device.foldable), ..self }
    }

    /// The codec a video leaves in when none is asked for: HEVC from a Mac, and from any other host,
    /// which encodes no HEVC, the one it was recorded in.
    pub fn video_codec(&self, manifest: &DaemonCaptureManifest) -> DaemonVideoCodec {
        let recorded = || {
            let segment = manifest.video.as_ref()?.segments.first()?;
            DaemonVideoCodec::from_raw(&segment.codec)
        };
        let picked = if cfg!(target_os = "macos") { Some(DaemonVideoCodec::Hevc) } else { recorded() };
        self.codec.or(picked).unwrap_or(DaemonVideoCodec::H264)
    }
}

/// Which Capture: one in the gallery by id, or a package anywhere on this host by absolute path.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum DaemonCaptureReference {
    Id(String),
    Path(PathBuf),
}

/// A foldable's 3D view as a client drew it, `age_nanoseconds` before the request arrived.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonTimedCaptureView {
    pub age_nanoseconds: u64,
    pub view: DaemonCaptureView,
}
