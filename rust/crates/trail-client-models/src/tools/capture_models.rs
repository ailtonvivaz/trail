//! Images and videos of a device (`.trailcapture` packages) and their exports.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::basics::{invalid_output, is_canonical_identifier, screen_rect, wire_metadata};
use crate::{ResponseMetadata, ScreenGeometry, ScreenPixelSize, ScreenRect, Timestamp, TrailClientError};

crate::wire_enum! {
    /// What a Capture holds: one picture of the device or a recording of it.
    CaptureKind {
        Image => "image",
        Video => "video",
    }
}

crate::wire_enum! {
    /// An image is `ready` once saved; a video is `recording` until stopped, then `ready`;
    /// `interrupted` is a video that ended before it was stopped: its device did not give its screen
    /// back (`CaptureVideo::interruptions`), or its daemon went away (its files are readable up to
    /// the last fragment written).
    CapturePhase {
        Recording => "recording",
        Ready => "ready",
        Interrupted => "interrupted",
    }
}

/// A foldable as a client drew it in 3D: the hinge, the model's rotation (a unit quaternion x, y,
/// z, w) and the share of the fold that turns the whole model, exactly as drawn. In a request,
/// `age_milliseconds` is how long before it was sent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureView {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub age_milliseconds: Option<i64>,
    #[serde(serialize_with = "crate::numbers")]
    pub hinge_angle_degrees: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub rotation: Vec<f64>,
    #[serde(serialize_with = "crate::numbers")]
    pub fold_turn_share: f64,
}

/// An image's screen and how the device was at that instant.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureImage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page_stop: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub page_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub viewport_height: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fixed_top_height: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fixed_bottom_height: Option<i64>,
    /// The upright PNG inside the Capture's folder.
    pub file: String,
    pub width: i64,
    pub height: i64,
    pub geometry: ScreenGeometry,
    #[serde(serialize_with = "crate::numbers", skip_serializing_if = "Option::is_none")]
    pub hinge_angle_degrees: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub view: Option<CaptureView>,
}

/// One panel's media while its buffer kept one shape.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureSegment {
    pub panel: String,
    pub file: String,
    pub width: i64,
    pub height: i64,
    pub codec: String,
    pub start_milliseconds: i64,
    pub frames: i64,
    pub skipped_frames: i64,
    pub byte_count: i64,
}

/// A video's panels as their native buffers lie plus its timeline of geometry and actions.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureVideo {
    /// Absent while recording, or when the video ended before it was stopped.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<Timestamp>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<i64>,
    /// The timeline file inside the package (JSON Lines).
    pub timeline: String,
    pub segments: Vec<CaptureSegment>,
    /// The device's sound: recorded, not asked for, or asked for and unavailable.
    pub sound: CaptureVideoSound,
    /// What the screen reader said during the recording, in order; empty when it said nothing. An
    /// export draws it on the picture and carries it as a subtitle track.
    pub captions: Vec<CaptureCaption>,
    /// Stretches without pictures, in order, because the device was lost while recording; absent
    /// when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interruptions: Option<Vec<CaptureInterruption>>,
    /// Where the picture stood still and the sound was silent for at least two seconds, in order;
    /// absent until the daemon knows (it reads a video recorded without them in the background).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub still_stretches: Option<Vec<CaptureStillStretch>>,
}

impl CaptureVideo {
    /// True when the screen reader spoke during the recording.
    pub fn speech(&self) -> bool {
        !self.captions.is_empty()
    }
}

/// A stretch of a video where the picture stood still and the sound was silent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureStillStretch {
    pub start_milliseconds: i64,
    pub duration_milliseconds: i64,
}

crate::wire_enum! {
    /// What a video export does with its still stretches: remove them or keep them. Half a second at
    /// both ends always plays, and sound is never removed.
    CapturePauses {
        Skip => "skip",
        Keep => "keep",
    }
}

/// A stretch of a video without pictures: the device's connection or its screen stream was lost
/// there.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureInterruption {
    /// From the video's start to when the loss was noticed.
    pub start_milliseconds: i64,
    /// Until the pictures came back; absent when they did not and the video ended there.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<i64>,
    /// The error code of what was lost (`runner_unavailable`, `device_changed`, …).
    pub code: String,
}

impl CaptureInterruption {
    /// How a person reads it: "no picture for 3.2 s at 24.2 s (runner_unavailable)".
    pub fn summary(&self) -> String {
        let start = format!("{:.1} s", self.start_milliseconds as f64 / 1000.0);
        match self.duration_milliseconds {
            None => format!("ended early at {start} ({})", self.code),
            Some(duration) => format!("no picture for {:.1} s at {start} ({})", duration as f64 / 1000.0, self.code),
        }
    }
}

/// One caption of a video: what the screen reader said, from `start_milliseconds` to
/// `end_milliseconds` of the video.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureCaption {
    pub text: String,
    pub start_milliseconds: i64,
    pub end_milliseconds: i64,
    /// When the voice would have said the whole text, when it was cut short.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub whole_end_milliseconds: Option<i64>,
}

/// The device's sound of a video. JSON: `{"state":"recorded","track":{...}}`, `{"state":"off"}` or
/// `{"state":"unavailable","reason":"..."}`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "lowercase")]
pub enum CaptureVideoSound {
    Recorded {
        track: CaptureAudioTrack,
    },
    Off,
    /// `ios_26_or_earlier`, `permission_denied`, `sound_setting_off`, `android_12_or_earlier` or
    /// `capture_failed`.
    Unavailable {
        reason: String,
    },
}

impl CaptureVideoSound {
    /// How a person reads the state: "recorded (aac, 12.3 s)", "off" or
    /// "unavailable (permission_denied)".
    pub fn summary(&self) -> String {
        match self {
            Self::Recorded { track } => {
                let recorded =
                    format!("recorded ({}, {:.1} s)", track.codec, track.duration_milliseconds as f64 / 1000.0);
                let Some(gaps) = track.gaps.as_ref().filter(|gaps| !gaps.is_empty()) else {
                    return recorded;
                };
                let intervals: Vec<String> = gaps
                    .iter()
                    .take(3)
                    .map(|gap| format!("{} ms at {} ms", gap.duration_milliseconds, gap.start_milliseconds))
                    .collect();
                let more = gaps.len() > intervals.len() || track.gaps_truncated == Some(true);
                format!("{recorded}, audio missing for {}{}", intervals.join(", "), if more { ", …" } else { "" })
            }
            Self::Off => "off".to_owned(),
            Self::Unavailable { reason } => format!("unavailable ({reason})"),
        }
    }
}

/// An interval during which the recorder could not collect audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureAudioGap {
    pub start_milliseconds: i64,
    pub duration_milliseconds: i64,
}

/// A video's sound file inside the package.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureAudioTrack {
    pub file: String,
    pub start_milliseconds: i64,
    /// `aac` or `aac-eld`.
    pub codec: String,
    pub sample_rate: i64,
    pub channels: i64,
    pub byte_count: i64,
    pub duration_milliseconds: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gaps: Option<Vec<CaptureAudioGap>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gaps_truncated: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureFrameLayer {
    /// `shell_underlay`, `shell_overlay` or `display_mask`; leave out one you do not know.
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mask_polarity: Option<String>,
    pub file: String,
    pub source: ScreenRect,
    pub destination: ScreenRect,
}

/// The device's 2D frame kept with a Capture: geometry here, each layer a PNG inside the package,
/// so it draws the same on a computer without that device.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureFrame {
    pub size: ScreenPixelSize,
    pub screen_rect: ScreenRect,
    /// Top left, top right, bottom right, bottom left.
    #[serde(serialize_with = "crate::numbers")]
    pub corner_radii: Vec<f64>,
    pub content_rotation: i64,
    pub layers: Vec<CaptureFrameLayer>,
}

/// An image or a video of a device: a `.trailcapture` package on the daemon's host (protocol
/// 1.31). Frame, background and 3D belong to export.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Capture {
    #[serde(rename = "captureId")]
    pub capture_id: String,
    pub kind: CaptureKind,
    /// The name a copy takes: the title, else the app and the device; never a date.
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub format_version: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub writer_version: Option<String>,
    /// This host's handle for the device, when it was captured here.
    #[serde(rename = "deviceId", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_name: Option<String>,
    #[serde(rename = "deviceOs", skip_serializing_if = "Option::is_none")]
    pub device_os: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application_version: Option<String>,
    pub phase: CapturePhase,
    pub created_at: Timestamp,
    /// The `.trailcapture` package on the daemon's host.
    pub path: String,
    pub foldable: bool,
    /// The captured device's hardware model (`DeviceDescriptor::hardware_model`): which 3D model
    /// a foldable's pictures are drawn on. Absent when it was not known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    /// The first picture as it will leave, full size (PNG inside the package), once drawn.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
    /// The preview at most 512 pixels on its longer side.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thumbnail: Option<String>,
    /// What the preview holds: `framed2D`, `fold3D` or `bare`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview_look: Option<String>,
    /// The 2D frame kept with it, when the device has one (a foldable draws in 3D instead).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<CaptureFrame>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<CaptureImage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub video: Option<CaptureVideo>,
    /// Active and recent export attempts for this package on the host.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exports: Option<Vec<CaptureExportStatus>>,
}

impl Capture {
    pub fn id(&self) -> &str {
        &self.capture_id
    }

    /// What to say of an export whose options ask for what only comes with the frame: the device has
    /// none, or the export left it out.
    pub fn unframed_note(&self, options: &CaptureExportOptions) -> Option<&'static str> {
        if options.framed == Some(false) {
            let ignored = options.background.is_some() || options.aspect.is_some() || options.touch_color.is_some();
            return ignored.then_some(
                "The screen was exported alone, without the frame; background, aspect and touches need the frame.",
            );
        }
        let without_frame = self.frame.is_none() && !self.foldable;
        without_frame.then_some(
            "Trail has no frame for this device, so the screen was exported alone; background, aspect and touches need a frame.",
        )
    }

    /// A file inside the package.
    pub fn url(&self, file: &str) -> PathBuf {
        Path::new(&self.path).join(file)
    }
}

/// Which Capture: one in the gallery by id, or a `.trailcapture` package anywhere on the daemon's
/// host by absolute path.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CaptureReference {
    Id(String),
    Path(String),
}

/// A package copied into the gallery; `imported` is false when the gallery already held its id.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CaptureImportResult {
    pub capture: Capture,
    pub imported: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureResult {
    pub capture: Capture,
    pub metadata: ResponseMetadata,
    /// Guidance about the device's sound that starting a video produced.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sound_advice: Option<Vec<CaptureSoundAdvice>>,
}

impl CaptureResult {
    pub fn with_sound_advice(self, sound_advice: Vec<CaptureSoundAdvice>) -> Self {
        Self { sound_advice: (!sound_advice.is_empty()).then_some(sound_advice), ..self }
    }
}

crate::wire_enum! {
    CaptureSoundAdviceKind {
        // A screen reader is on and the video records no sound, so its speech is lost.
        ScreenReaderSpeechNotRecorded => "screenReaderSpeechNotRecorded",
        // macOS refused System Audio Recording for Trail.
        SystemAudioPermissionDenied => "systemAudioPermissionDenied",
        // The video asked for sound but Record Device Sound is off (iOS Simulator).
        SoundSettingOff => "soundSettingOff",
    }
}

/// Which client words the advice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CaptureSoundAdviceSurface {
    Cli,
    Mcp,
}

/// A short note about the device's sound after a video starts. One shared decision for the CLI and
/// the MCP; only the wording of the command to run differs by surface.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CaptureSoundAdvice {
    pub kind: CaptureSoundAdviceKind,
    /// The reader's name for a person ("VoiceOver"), for `ScreenReaderSpeechNotRecorded`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reader: Option<String>,
}

impl CaptureSoundAdvice {
    pub fn text(&self, surface: CaptureSoundAdviceSurface) -> String {
        use CaptureSoundAdviceSurface::{Cli, Mcp};
        match self.kind {
            CaptureSoundAdviceKind::ScreenReaderSpeechNotRecorded => {
                let name = self.reader.as_deref().unwrap_or("The screen reader");
                match surface {
                    Cli => format!("{name} is on; pass --device-sound on to keep its speech."),
                    Mcp => format!("{name} is on; pass deviceSound: true to keep its speech."),
                }
            }
            CaptureSoundAdviceKind::SystemAudioPermissionDenied => "No device sound: macOS refused System Audio Recording. Allow Trail in System Settings > Privacy & Security > Screen & System Audio Recording.".to_owned(),
            CaptureSoundAdviceKind::SoundSettingOff => match surface {
                Cli => "No device sound: Record Device Sound is off. Turn it on with trail capture settings --device-sound on.".to_owned(),
                Mcp => "No device sound: Record Device Sound is off. Turn it on with set_capture_settings deviceSound: true.".to_owned(),
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CaptureListResult {
    #[serde(rename = "pageScans", default, skip_serializing_if = "Vec::is_empty")]
    pub page_scans: Vec<api::PageScan>,
    pub captures: Vec<Capture>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    CaptureCodec {
        Hevc => "hevc",
        H264 => "h264",
    }
}

crate::wire_enum! {
    /// The picture's proportion, the device centered in it.
    CaptureAspect {
        Square => "square",
        Portrait => "portrait",
        FourByFive => "fourByFive",
        Landscape => "landscape",
    }
}

/// How a Capture leaves: in its device's frame (a foldable always shows its 3D model) on a
/// background, in a proportion, with a video's touches; or the screen upright as drawn. Unset
/// fields take the daemon's defaults (framed, light gray, square, touches on, HEVC).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureExportOptions {
    /// A fresh identifier per export, retained across transport recovery for that attempt.
    #[serde(rename = "exportID", skip_serializing_if = "Option::is_none")]
    pub export_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub framed: Option<bool>,
    /// `#RRGGBB`, or `none` for an image with nothing behind the device.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aspect: Option<CaptureAspect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub touches: Option<bool>,
    /// `#RRGGBB`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub touch_color: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codec: Option<CaptureCodec>,
    /// A video's screen reader speech, drawn on the picture and as a subtitle track (the daemon's
    /// default is true).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub captions: Option<bool>,
    /// A video's still stretches (the daemon's default is `skip`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pauses: Option<CapturePauses>,
}

/// A Capture written out, on the daemon's host.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureExport {
    #[serde(rename = "exportId", skip_serializing_if = "Option::is_none")]
    pub export_id: Option<String>,
    #[serde(rename = "captureId")]
    pub capture_id: String,
    pub kind: CaptureKind,
    pub path: String,
    pub width: i64,
    pub height: i64,
    pub byte_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codec: Option<CaptureCodec>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frames: Option<i64>,
    /// True when the video carries the screen reader's speech as a subtitle track.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub captions: Option<bool>,
}

crate::wire_enum! {
    CaptureExportStatusPhase {
        Rendering => "rendering",
        Completed => "completed",
        Failed => "failed",
        Interrupted => "interrupted",
        Unavailable => "unavailable",
    }
}

/// One export attempt. Its file is available only when the host confirms completion.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaptureExportStatus {
    #[serde(rename = "exportId")]
    pub export_id: String,
    pub phase: CaptureExportStatusPhase,
    pub started_at: Timestamp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<CaptureExport>,
}

impl CaptureExportStatus {
    pub fn summary(&self) -> String {
        let prefix = format!("Export {}  {}", self.export_id, self.phase);
        match (self.phase, &self.result, self.progress) {
            (CaptureExportStatusPhase::Completed, Some(result), _) => {
                format!("{prefix}  {}", result.path)
            }
            (CaptureExportStatusPhase::Rendering, _, Some(progress)) => {
                format!("{prefix}  {progress}%")
            }
            _ => prefix,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CaptureExportResult {
    pub export: CaptureExport,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CaptureDeleteResult {
    pub deleted: Vec<String>,
    pub metadata: ResponseMetadata,
}

impl From<CaptureKind> for api::CaptureKind {
    fn from(kind: CaptureKind) -> Self {
        match kind {
            CaptureKind::Image => Self::Image,
            CaptureKind::Video => Self::Video,
        }
    }
}

impl From<CaptureAspect> for api::CaptureAspect {
    fn from(aspect: CaptureAspect) -> Self {
        match aspect {
            CaptureAspect::Square => Self::Square,
            CaptureAspect::Portrait => Self::Portrait,
            CaptureAspect::FourByFive => Self::FourByFive,
            CaptureAspect::Landscape => Self::Landscape,
        }
    }
}

impl From<CaptureCodec> for api::CaptureCodec {
    fn from(codec: CaptureCodec) -> Self {
        match codec {
            CaptureCodec::Hevc => Self::Hevc,
            CaptureCodec::H264 => Self::H264,
        }
    }
}

impl From<CapturePauses> for api::CapturePauses {
    fn from(pauses: CapturePauses) -> Self {
        match pauses {
            CapturePauses::Skip => Self::Skip,
            CapturePauses::Keep => Self::Keep,
        }
    }
}

impl From<&CaptureView> for api::CaptureView {
    fn from(view: &CaptureView) -> Self {
        Self {
            age_milliseconds: view.age_milliseconds,
            hinge_angle_degrees: view.hinge_angle_degrees,
            rotation: view.rotation.clone(),
            fold_turn_share: view.fold_turn_share,
        }
    }
}

impl CaptureReference {
    /// The `captureId` and `path` of a request: exactly one of them.
    fn wire(&self) -> (Option<String>, Option<String>) {
        match self {
            Self::Id(capture_id) => (Some(capture_id.clone()), None),
            Self::Path(path) => (None, Some(path.clone())),
        }
    }
}

impl From<&CaptureReference> for api::CaptureReadRequest {
    fn from(reference: &CaptureReference) -> Self {
        let (capture_id, path) = reference.wire();
        Self { capture_id, path }
    }
}

impl CaptureExportOptions {
    /// The export request for `reference`, identified by `export_id` so a lost reply can be found
    /// again among the Capture's receipts.
    pub fn wire_request(&self, reference: &CaptureReference, export_id: &str) -> api::CaptureExportRequest {
        let (capture_id, path) = reference.wire();
        api::CaptureExportRequest {
            export_id: Some(export_id.to_owned()),
            capture_id,
            path,
            framed: self.framed,
            background: self.background.clone(),
            aspect: self.aspect.map(Into::into),
            touches: self.touches,
            touch_color: self.touch_color.clone(),
            codec: self.codec.map(Into::into),
            captions: self.captions,
            pauses: self.pauses.map(Into::into),
        }
    }
}

/// A UUID written in its hyphenated form, in either case, as lowercase text.
fn canonical_uuid(text: &str) -> Option<String> {
    let valid = text.len() == 36
        && text.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) { byte == b'-' } else { byte.is_ascii_hexdigit() }
        });
    valid.then(|| text.to_ascii_lowercase())
}

/// Whether two export identifiers name the same attempt.
pub fn is_same_capture_export(first: &str, second: &str) -> bool {
    canonical_uuid(first).is_some_and(|uuid| canonical_uuid(second) == Some(uuid))
}

fn timestamp(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

impl TryFrom<api::CaptureVideoSound> for CaptureVideoSound {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureVideoSound) -> Result<Self, Self::Error> {
        match source.state {
            api::CaptureSoundState::Recorded => {
                let track = source.track.ok_or_else(|| invalid_output("captureVideo.sound.track"))?;
                let gaps = track
                    .gaps
                    .map(|gaps| {
                        gaps.into_iter()
                            .map(|gap| {
                                if gap.start_milliseconds < 0 || gap.duration_milliseconds <= 0 {
                                    return Err(invalid_output("captureVideo.sound.track.gaps"));
                                }
                                Ok(CaptureAudioGap {
                                    start_milliseconds: gap.start_milliseconds,
                                    duration_milliseconds: gap.duration_milliseconds,
                                })
                            })
                            .collect::<Result<Vec<_>, _>>()
                    })
                    .transpose()?;
                Ok(Self::Recorded {
                    track: CaptureAudioTrack {
                        file: track.file,
                        start_milliseconds: track.start_milliseconds,
                        codec: track.codec,
                        sample_rate: track.sample_rate,
                        channels: track.channels,
                        byte_count: track.byte_count,
                        duration_milliseconds: track.duration_milliseconds,
                        gaps,
                        gaps_truncated: track.gaps_truncated,
                    },
                })
            }
            api::CaptureSoundState::Off => Ok(Self::Off),
            api::CaptureSoundState::Unavailable => {
                let reason = source.reason.ok_or_else(|| invalid_output("captureVideo.sound.reason"))?;
                Ok(Self::Unavailable { reason: reason.as_str().to_owned() })
            }
        }
    }
}

impl From<api::CaptureView> for CaptureView {
    fn from(source: api::CaptureView) -> Self {
        Self {
            age_milliseconds: source.age_milliseconds,
            hinge_angle_degrees: source.hinge_angle_degrees,
            rotation: source.rotation,
            fold_turn_share: source.fold_turn_share,
        }
    }
}

impl TryFrom<api::CaptureExport> for CaptureExport {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureExport) -> Result<Self, Self::Error> {
        let kind = CaptureKind::from_raw(source.kind.as_str()).ok_or_else(|| invalid_output("captureExport.kind"))?;
        Ok(Self {
            export_id: source.export_id,
            capture_id: source.capture_id,
            kind,
            path: source.path,
            width: source.width,
            height: source.height,
            byte_count: source.byte_count,
            codec: source.codec.and_then(|codec| CaptureCodec::from_raw(codec.as_str())),
            duration_milliseconds: source.duration_milliseconds,
            frames: source.frames,
            captions: source.captions,
        })
    }
}

fn capture_frame(source: api::CaptureFrame) -> Result<CaptureFrame, TrailClientError> {
    Ok(CaptureFrame {
        size: ScreenPixelSize { width: source.size.width, height: source.size.height },
        screen_rect: screen_rect(source.screen_rect, true)?,
        corner_radii: vec![
            source.corner_radii.top_left,
            source.corner_radii.top_right,
            source.corner_radii.bottom_right,
            source.corner_radii.bottom_left,
        ],
        content_rotation: source.content_rotation,
        layers: source
            .layers
            .into_iter()
            .map(|layer| {
                Ok(CaptureFrameLayer {
                    role: layer.role,
                    mask_polarity: layer.mask_polarity,
                    file: layer.file,
                    source: screen_rect(layer.source, false)?,
                    destination: screen_rect(layer.destination, false)?,
                })
            })
            .collect::<Result<_, TrailClientError>>()?,
    })
}

fn capture_image(source: api::CaptureImage) -> Result<CaptureImage, TrailClientError> {
    Ok(CaptureImage {
        page_stop: source.page_stop,
        page_count: source.page_count,
        viewport_height: source.viewport_height,
        fixed_top_height: source.fixed_top_height,
        fixed_bottom_height: source.fixed_bottom_height,
        file: source.file,
        width: source.width,
        height: source.height,
        geometry: source.geometry.try_into()?,
        hinge_angle_degrees: source.hinge_angle_degrees,
        view: source.view.map(CaptureView::from),
    })
}

fn capture_video(source: api::CaptureVideo) -> Result<CaptureVideo, TrailClientError> {
    Ok(CaptureVideo {
        ended_at: source.ended_at.map(|text| timestamp(&text, "capture.video.endedAt")).transpose()?,
        duration_milliseconds: source.duration_milliseconds,
        timeline: source.timeline,
        segments: source
            .segments
            .into_iter()
            .map(|segment| CaptureSegment {
                panel: segment.panel,
                file: segment.file,
                width: segment.width,
                height: segment.height,
                codec: segment.codec,
                start_milliseconds: segment.start_milliseconds,
                frames: segment.frames,
                skipped_frames: segment.skipped_frames,
                byte_count: segment.byte_count,
            })
            .collect(),
        sound: source.sound.try_into()?,
        captions: source
            .captions
            .unwrap_or_default()
            .into_iter()
            .map(|caption| CaptureCaption {
                text: caption.text,
                start_milliseconds: caption.start_milliseconds,
                end_milliseconds: caption.end_milliseconds,
                whole_end_milliseconds: caption.whole_end_milliseconds,
            })
            .collect(),
        interruptions: source.interruptions.map(|interruptions| {
            interruptions
                .into_iter()
                .map(|interruption| CaptureInterruption {
                    start_milliseconds: interruption.start_milliseconds,
                    duration_milliseconds: interruption.duration_milliseconds,
                    code: interruption.code.as_str().to_owned(),
                })
                .collect()
        }),
        still_stretches: source.still_stretches.map(|stretches| {
            stretches
                .into_iter()
                .map(|stretch| CaptureStillStretch {
                    start_milliseconds: stretch.start_milliseconds,
                    duration_milliseconds: stretch.duration_milliseconds,
                })
                .collect()
        }),
    })
}

/// One receipt of the Capture `capture_id`: its result belongs to that Capture and attempt.
fn export_status(
    source: api::CaptureExportStatus,
    capture_id: &str,
    kind: CaptureKind,
) -> Result<CaptureExportStatus, TrailClientError> {
    let invalid = || invalid_output("capture.exports");
    let phase = CaptureExportStatusPhase::from_raw(source.phase.as_str()).ok_or_else(invalid)?;
    let completed = phase == CaptureExportStatusPhase::Completed;
    if canonical_uuid(&source.export_id).is_none()
        || !source.progress.is_none_or(|progress| (0..=100).contains(&progress) && (progress != 100 || completed))
        || completed != source.result.is_some()
    {
        return Err(invalid());
    }
    let result = source.result.map(CaptureExport::try_from).transpose()?;
    if let Some(result) = &result {
        let same_attempt = result.export_id.as_deref().is_some_and(|id| is_same_capture_export(id, &source.export_id));
        if result.capture_id != capture_id || result.kind != kind || !same_attempt {
            return Err(invalid_output("capture.exports.result"));
        }
    }
    Ok(CaptureExportStatus {
        export_id: source.export_id,
        phase,
        started_at: timestamp(&source.started_at, "capture.exports.startedAt")?,
        progress: source.progress,
        result,
    })
}

impl TryFrom<api::Capture> for Capture {
    type Error = TrailClientError;

    fn try_from(source: api::Capture) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("capture.identity");
        let kind = CaptureKind::from_raw(source.kind.as_str()).ok_or_else(invalid)?;
        let phase = CapturePhase::from_raw(source.phase.as_str()).ok_or_else(invalid)?;
        if !source.device_id.as_deref().is_none_or(is_canonical_identifier) || source.capture_id.is_empty() {
            return Err(invalid());
        }
        let exports = source
            .exports
            .map(|receipts| {
                receipts
                    .into_iter()
                    .map(|receipt| export_status(receipt, &source.capture_id, kind))
                    .collect::<Result<Vec<_>, _>>()
            })
            .transpose()?;
        Ok(Self {
            capture_id: source.capture_id,
            kind,
            name: source.name,
            title: source.title,
            format_version: source.format_version,
            writer_version: source.writer_version,
            device_id: source.device_id,
            device_name: source.device_name,
            device_os: source.device_os,
            application_id: source.application_id,
            application_name: source.application_name,
            application_version: source.application_version,
            phase,
            created_at: timestamp(&source.created_at, "capture.createdAt")?,
            path: source.path,
            foldable: source.foldable,
            hardware_model: source.hardware_model,
            preview: source.preview,
            thumbnail: source.thumbnail,
            preview_look: source.preview_look,
            frame: source.frame.map(capture_frame).transpose()?,
            image: source.image.map(capture_image).transpose()?,
            video: source.video.map(capture_video).transpose()?,
            exports,
        })
    }
}

impl TryFrom<api::CaptureResponse> for CaptureResult {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureResponse) -> Result<Self, Self::Error> {
        Ok(Self { capture: source.capture.try_into()?, metadata: wire_metadata(source.metadata), sound_advice: None })
    }
}

impl TryFrom<api::CaptureListResponse> for CaptureListResult {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureListResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            page_scans: source.page_scans.unwrap_or_default(),
            captures: source.captures.into_iter().map(Capture::try_from).collect::<Result<_, _>>()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CaptureImportResponse> for CaptureImportResult {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureImportResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            capture: source.capture.try_into()?,
            imported: source.imported,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CaptureExportResponse> for CaptureExportResult {
    type Error = TrailClientError;

    fn try_from(source: api::CaptureExportResponse) -> Result<Self, Self::Error> {
        Ok(Self { export: source.export.try_into()?, metadata: wire_metadata(source.metadata) })
    }
}

impl From<api::CaptureDeleteResponse> for CaptureDeleteResult {
    fn from(source: api::CaptureDeleteResponse) -> Self {
        Self { deleted: source.deleted, metadata: wire_metadata(source.metadata) }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;

    const EXPORT: &str = "0A1B2C3D-0000-4000-8000-000000000001";

    fn video_capture(sound: Value, exports: Value) -> api::Capture {
        let mut value = json!({
            "captureId": "capture-1", "kind": "video", "name": "Example App",
            "formatVersion": 1, "phase": "ready", "createdAt": "2026-01-02T03:04:05Z",
            "path": "/Users/dev/capture-1.trailcapture", "foldable": false,
            "video": {"timeline": "video/timeline.jsonl", "segments": [], "sound": sound},
        });
        if !exports.is_null() {
            value["exports"] = exports;
        }
        serde_json::from_value(value).expect("capture")
    }

    fn receipt(phase: &str, result: Option<&str>) -> Value {
        let mut value = json!({
            "exportId": EXPORT, "phase": phase, "startedAt": "2026-01-02T03:04:05Z",
        });
        if let Some(id) = result {
            value["result"] = json!({
                "captureId": "capture-1", "kind": "video", "path": "/Users/dev/clip.mp4",
                "width": 1080, "height": 1080, "byteCount": 10, "exportId": id,
            });
        }
        json!([value])
    }

    #[test]
    fn a_video_capture_prints_captions_even_when_empty_and_leaves_out_absent_keys() {
        let capture = Capture::try_from(video_capture(json!({"state": "off"}), Value::Null)).expect("valid capture");
        assert_eq!(
            serde_json::to_value(capture).expect("json"),
            json!({
                "captureId": "capture-1", "kind": "video", "name": "Example App",
                "formatVersion": 1, "phase": "ready", "createdAt": "2026-01-02T03:04:05Z",
                "path": "/Users/dev/capture-1.trailcapture", "foldable": false,
                "video": {
                    "timeline": "video/timeline.jsonl", "segments": [],
                    "sound": {"state": "off"}, "captions": [],
                },
            })
        );
    }

    #[test]
    fn sound_states_round_trip_and_read_as_a_person_would() {
        let unavailable = CaptureVideoSound::Unavailable { reason: "permission_denied".to_owned() };
        assert_eq!(
            serde_json::to_string(&unavailable).expect("json"),
            r#"{"state":"unavailable","reason":"permission_denied"}"#
        );
        assert_eq!(unavailable.summary(), "unavailable (permission_denied)");

        let gaps: Vec<_> =
            (0..4).map(|index| json!({"startMilliseconds": index * 1000, "durationMilliseconds": 20})).collect();
        let recorded = video_capture(
            json!({"state": "recorded", "track": {
                "file": "video/audio.m4a", "startMilliseconds": 0, "codec": "aac",
                "sampleRate": 48000, "channels": 2, "byteCount": 1,
                "durationMilliseconds": 12300, "gaps": gaps,
            }}),
            Value::Null,
        );
        let sound = Capture::try_from(recorded).expect("valid capture").video.expect("video").sound;
        assert_eq!(
            sound.summary(),
            "recorded (aac, 12.3 s), audio missing for 20 ms at 0 ms, 20 ms at 1000 ms, \
             20 ms at 2000 ms, …"
        );
        let text = serde_json::to_string(&sound).expect("json");
        assert_eq!(serde_json::from_str::<CaptureVideoSound>(&text).expect("sound"), sound);
    }

    #[test]
    fn a_sound_missing_its_track_or_reason_is_refused() {
        for (state, field) in [("recorded", "captureVideo.sound.track"), ("unavailable", "captureVideo.sound.reason")] {
            let capture = video_capture(json!({"state": state}), Value::Null);
            assert_eq!(Capture::try_from(capture), Err(invalid_output(field)));
        }
    }

    #[test]
    fn an_export_receipt_has_a_result_exactly_when_completed_and_for_the_same_attempt() {
        let off = || json!({"state": "off"});
        let done = video_capture(off(), receipt("completed", Some(&EXPORT.to_lowercase())));
        let exports = Capture::try_from(done).expect("valid").exports.expect("exports");
        assert_eq!(exports[0].summary(), format!("Export {EXPORT}  completed  /Users/dev/clip.mp4"));
        assert_eq!(
            Capture::try_from(video_capture(off(), receipt("completed", None))),
            Err(invalid_output("capture.exports"))
        );
        let other = "0A1B2C3D-0000-4000-8000-000000000002";
        assert_eq!(
            Capture::try_from(video_capture(off(), receipt("completed", Some(other)))),
            Err(invalid_output("capture.exports.result"))
        );
    }

    #[test]
    fn an_export_request_names_the_capture_by_id_or_path_and_keeps_unset_options_out() {
        let options = CaptureExportOptions { aspect: Some(CaptureAspect::FourByFive), ..Default::default() };
        let request = options.wire_request(&CaptureReference::Id("capture-1".to_owned()), EXPORT);
        assert_eq!(
            serde_json::to_value(request).expect("json"),
            json!({"exportId": EXPORT, "captureId": "capture-1", "aspect": "fourByFive"})
        );
        let path = CaptureReference::Path("/Users/dev/a.trailcapture".to_owned());
        assert_eq!(
            serde_json::to_value(api::CaptureReadRequest::from(&path)).expect("json"),
            json!({"path": "/Users/dev/a.trailcapture"})
        );
    }

    #[test]
    fn an_interruption_says_where_and_for_how_long() {
        let mut interruption = CaptureInterruption {
            start_milliseconds: 24_200,
            duration_milliseconds: Some(3_200),
            code: "runner_unavailable".to_owned(),
        };
        assert_eq!(interruption.summary(), "no picture for 3.2 s at 24.2 s (runner_unavailable)");
        interruption.duration_milliseconds = None;
        assert_eq!(interruption.summary(), "ended early at 24.2 s (runner_unavailable)");
    }

    #[test]
    fn sound_advice_words_the_command_per_surface_and_is_absent_when_empty() {
        let advice = CaptureSoundAdvice {
            kind: CaptureSoundAdviceKind::ScreenReaderSpeechNotRecorded,
            reader: Some("VoiceOver".to_owned()),
        };
        assert_eq!(
            advice.text(CaptureSoundAdviceSurface::Cli),
            "VoiceOver is on; pass --device-sound on to keep its speech."
        );
        assert_eq!(
            advice.text(CaptureSoundAdviceSurface::Mcp),
            "VoiceOver is on; pass deviceSound: true to keep its speech."
        );
        let result = CaptureResult {
            capture: Capture::try_from(video_capture(json!({"state": "off"}), Value::Null)).expect("valid capture"),
            metadata: ResponseMetadata {
                protocol_version: crate::TrailProtocolVersion::CURRENT,
                correlation_id: "c".to_owned(),
            },
            sound_advice: None,
        };
        assert_eq!(result.with_sound_advice(Vec::new()).sound_advice, None);
    }
}
