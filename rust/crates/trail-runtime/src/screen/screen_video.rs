//! Screen video: a Session's screen recorded into a folder of media files and a timeline of what
//! happened around it.

use std::fs::File;
use std::future::Future;
use std::io::Write as _;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use serde::{Deserialize, Serialize, Serializer};
use serde_json::Value;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use super::{ScreenGeometry, ScreenPixelSize};
use crate::DeviceId;
use crate::session::DeviceSessionConnection;
use crate::wire::number;

static LOG: Logger = Logger::new(Area::Runtime, "session");

/// Platform capability of a Session that can record its screen into a video: every panel as its
/// native buffer lies (no frame, no turn), plus a timeline of what happened around it (geometry,
/// actions). Frame, background and the fold's 3D are drawn when a video is exported, never while
/// recording, so a video can be exported again in another look without recording it again.
#[async_trait]
pub trait ScreenVideoConnection: DeviceSessionConnection {
    /// Starts recording into `request.directory` and returns once the first panel is bound.
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>>;
}

#[derive(Clone)]
pub struct ScreenVideoRequest {
    /// An empty folder the recording owns: media files go here, named by the provider, and the
    /// timeline as `TIMELINE_FILENAME`.
    pub directory: PathBuf,
    /// Whether to record the device's sound next to the picture: the effective request, already
    /// resolved from the setting and the per-recording override.
    pub sound: bool,
    /// The recording this one goes on from, when its Session ended before it was stopped: same
    /// folder, same timeline, same clock. `None` starts a new video.
    pub continuing: Option<Arc<dyn ScreenVideoContinuation>>,
}

impl ScreenVideoRequest {
    pub const TIMELINE_FILENAME: &'static str = "timeline.jsonl";

    pub fn new(directory: impl Into<PathBuf>, sound: bool) -> Self {
        Self {
            directory: directory.into(),
            sound,
            continuing: None,
        }
    }
}

/// A recording that lost its Session, held open for the one that follows on the next Session: its
/// pictures so far are closed and readable, its timeline (and sound file) still take what comes.
/// The provider that handed it over takes it back in `ScreenVideoRequest::continuing`.
#[async_trait]
pub trait ScreenVideoContinuation: Send + Sync {
    fn timeline(&self) -> Arc<ScreenVideoTimeline>;

    /// Where the pictures recorded so far end, in nanoseconds from the video's start.
    fn end_nanoseconds(&self) -> u64;

    /// No recording follows: closes what was held open and returns everything recorded.
    /// Idempotent.
    async fn finish(&self) -> ScreenVideoMedia;
}

/// Why a recording's stream or writer ended on its own.
pub type ScreenVideoUnexpectedTermination =
    Pin<Box<dyn Future<Output = Option<TrailError>> + Send>>;

#[async_trait]
pub trait PlatformScreenVideoRecording: Send + Sync {
    /// Its zero is the instant the provider began taking frames, so the video opens on a picture.
    fn timeline(&self) -> Arc<ScreenVideoTimeline>;

    /// Resolves with an error if the recording's stream or writer terminates unexpectedly before
    /// `stop()` is called, or `None` when stopped normally. `None` here on providers that do not
    /// push mid-recording termination.
    fn unexpected_termination(&self) -> Option<ScreenVideoUnexpectedTermination> {
        None
    }

    /// Nanoseconds from the video's start to this recording's first picture: zero, unless it
    /// continues another.
    fn start_nanoseconds(&self) -> u64 {
        0
    }

    /// The Session is going away, or the stream already went: lets go of the device and holds the
    /// video open for the recording that continues it. The recording stops taking pictures before
    /// this returns, so the teardown that follows never reads as a failure of its own. The task
    /// gives `None` when the provider cannot continue a recording; it is then stopped, with its
    /// files closed.
    fn suspend(self: Arc<Self>) -> JoinHandle<Option<Arc<dyn ScreenVideoContinuation>>>
    where
        Self: 'static,
    {
        tokio::spawn(async move {
            self.stop().await;
            None
        })
    }

    /// Stops recording, closes every file and returns what was written. Idempotent: a second call
    /// returns the same media.
    async fn stop(&self) -> ScreenVideoMedia;
}

/// Why a video ended before anybody stopped it.
#[derive(Clone)]
pub struct ScreenVideoTermination {
    pub error: TrailError,
    /// What the next Session needs to go on recording the same video; `None` when it ended for
    /// good.
    pub continuation: Option<Arc<dyn ScreenVideoContinuation>>,
}

/// `None` while the video records; `Some(None)` once stopped by who recorded it.
type Ended = Option<Option<ScreenVideoTermination>>;

/// How a video ended, told once to everyone who asks: the first answer stays.
pub struct ScreenVideoEnding(watch::Sender<Ended>);

impl Default for ScreenVideoEnding {
    fn default() -> Self {
        Self(watch::Sender::new(None))
    }
}

impl ScreenVideoEnding {
    pub fn new() -> Self {
        Self::default()
    }

    /// `None`: the video was stopped by who recorded it.
    pub fn resolve(&self, termination: Option<ScreenVideoTermination>) {
        self.0.send_if_modified(|ended| {
            let first = ended.is_none();
            if first {
                *ended = Some(termination);
            }
            first
        });
    }

    pub async fn value(&self) -> Option<ScreenVideoTermination> {
        let mut receiver = self.0.subscribe();
        // The sender lives in `self`, so the channel cannot close while this waits.
        match receiver.wait_for(Option::is_some).await {
            Ok(ended) => ended.clone().flatten(),
            Err(_) => None,
        }
    }
}

/// The media of a stopped video: one segment per panel and buffer shape (a panel whose buffer
/// changes shape, a turned classic simulator or the Duo's inner panel laid out upright, starts a
/// new segment).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoMedia {
    pub segments: Vec<ScreenVideoSegment>,
    pub duration_nanoseconds: u64,
    /// What became of the device's sound: recorded, not asked for, or asked for and unavailable.
    #[serde(default)]
    pub sound: ScreenVideoSound,
    /// Where the picture stood still and the sound was silent for at least
    /// `StillStretches::MINIMUM_DURATION`, found while recording; `None` when the recorder could
    /// not tell (the video is then read from its files when an edit needs it).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub still_stretches: Option<Vec<ScreenVideoStretch>>,
}

/// A span of a video's clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoStretch {
    pub start_nanoseconds: u64,
    pub duration_nanoseconds: u64,
}

impl From<Range<u64>> for ScreenVideoStretch {
    fn from(range: Range<u64>) -> Self {
        Self {
            start_nanoseconds: range.start,
            duration_nanoseconds: range.end - range.start,
        }
    }
}

impl ScreenVideoStretch {
    /// Saturates instead of trapping: a manifest from elsewhere may hold any numbers.
    pub fn range(&self) -> Range<u64> {
        self.start_nanoseconds
            ..self
                .start_nanoseconds
                .saturating_add(self.duration_nanoseconds)
    }
}

/// The device's sound of a video. JSON: `{"state":"recorded","track":{...}}`, `{"state":"off"}` or
/// `{"state":"unavailable","reason":"..."}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "SoundFields", into = "SoundFields")]
pub enum ScreenVideoSound {
    Recorded(ScreenAudioTrack),
    /// Not asked for.
    #[default]
    Off,
    /// Asked for, and the device could not give it.
    Unavailable(ScreenVideoSoundUnavailableReason),
}

/// The wire shape of `ScreenVideoSound`.
#[derive(Clone, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "lowercase")]
enum SoundFields {
    Recorded {
        track: ScreenAudioTrack,
    },
    Off,
    Unavailable {
        reason: ScreenVideoSoundUnavailableReason,
    },
}

impl From<SoundFields> for ScreenVideoSound {
    fn from(fields: SoundFields) -> Self {
        match fields {
            SoundFields::Recorded { track } => Self::Recorded(track),
            SoundFields::Off => Self::Off,
            SoundFields::Unavailable { reason } => Self::Unavailable(reason),
        }
    }
}

impl From<ScreenVideoSound> for SoundFields {
    fn from(sound: ScreenVideoSound) -> Self {
        match sound {
            ScreenVideoSound::Recorded(track) => Self::Recorded { track },
            ScreenVideoSound::Off => Self::Off,
            ScreenVideoSound::Unavailable(reason) => Self::Unavailable { reason },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ScreenVideoSoundUnavailableReason {
    #[serde(rename = "ios_26_or_earlier")]
    Ios26OrEarlier,
    #[serde(rename = "permission_denied")]
    PermissionDenied,
    /// The iOS Simulator's gate is closed: Record Device Sound is off and only this video asked
    /// for sound.
    #[serde(rename = "sound_setting_off")]
    SoundSettingOff,
    #[serde(rename = "android_12_or_earlier")]
    Android12OrEarlier,
    #[serde(rename = "capture_failed")]
    CaptureFailed,
}

impl ScreenVideoSoundUnavailableReason {
    pub const ALL: [Self; 5] = [
        Self::Ios26OrEarlier,
        Self::PermissionDenied,
        Self::SoundSettingOff,
        Self::Android12OrEarlier,
        Self::CaptureFailed,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ios26OrEarlier => "ios_26_or_earlier",
            Self::PermissionDenied => "permission_denied",
            Self::SoundSettingOff => "sound_setting_off",
            Self::Android12OrEarlier => "android_12_or_earlier",
            Self::CaptureFailed => "capture_failed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ScreenAudioCodec {
    #[serde(rename = "aac")]
    Aac,
    #[serde(rename = "aac-eld")]
    AacEld,
}

impl ScreenAudioCodec {
    pub const ALL: [Self; 2] = [Self::Aac, Self::AacEld];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Aac => "aac",
            Self::AacEld => "aac-eld",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// Time on the video clock when the recorder could not collect audio. Quiet samples from a working
/// source are still recorded sound.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenAudioGap {
    pub start_nanoseconds: u64,
    pub duration_nanoseconds: u64,
}

/// The sound file of a video, one track for the whole recording.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenAudioTrack {
    /// File name inside the video's folder (`audio.m4a`).
    pub file: String,
    /// Nanoseconds from the video's start (the recording clock, as the segments') to the first
    /// sample.
    pub start_nanoseconds: u64,
    pub codec: ScreenAudioCodec,
    pub sample_rate: i64,
    pub channels: i64,
    pub byte_count: u64,
    pub duration_nanoseconds: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gaps: Option<Vec<ScreenAudioGap>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gaps_truncated: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoSegment {
    /// The panel the segment shows, stable within the video (the provider's framebuffer
    /// identity).
    pub panel: String,
    /// File name inside the video's folder.
    pub file: String,
    pub pixel_size: ScreenPixelSize,
    pub codec: String,
    /// Nanoseconds from the video's start to the segment's first frame.
    pub start_nanoseconds: u64,
    pub frames: u64,
    /// Frames replaced while the encoder was busy, or refused by a writer that was not ready.
    pub skipped_frames: u64,
    pub byte_count: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenVideoEventKind {
    /// A panel's segment begins (`panel`, `file`, `pixelSize`).
    Segment,
    /// The screen's geometry: interface rotation, held orientation, lit panel and posture.
    Geometry,
    /// An input action dispatched to the device (`action`).
    Action,
    /// A microphone source change or the start or end of audio delivery.
    Microphone,
    /// A foldable's hinge reading (`hingeAngleDegrees`: 180 flat open, 0 closed).
    Fold,
    /// A foldable as a client drew it in 3D: `hingeAngleDegrees`, `rotation` (a unit quaternion
    /// x, y, z, w) and `foldTurnShare`, exactly as drawn.
    View,
    /// A phrase the device's screen reader said (`speech`), at `t` when the voice began it.
    Speech,
}

impl ScreenVideoEventKind {
    pub const ALL: [Self; 7] = [
        Self::Segment,
        Self::Geometry,
        Self::Action,
        Self::Microphone,
        Self::Fold,
        Self::View,
        Self::Speech,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Segment => "segment",
            Self::Geometry => "geometry",
            Self::Action => "action",
            Self::Microphone => "microphone",
            Self::Fold => "fold",
            Self::View => "view",
            Self::Speech => "speech",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

fn optional_number<S: Serializer>(value: &Option<f64>, serializer: S) -> Result<S::Ok, S::Error> {
    match value {
        Some(value) => number(value, serializer),
        None => serializer.serialize_none(),
    }
}

fn optional_numbers<S: Serializer>(
    values: &Option<Vec<f64>>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    #[derive(Serialize)]
    struct Number(#[serde(serialize_with = "number")] f64);
    match values {
        Some(values) => serializer.collect_seq(values.iter().map(|&v| Number(v))),
        None => serializer.serialize_none(),
    }
}

/// One thing that happened during a video, at `t` nanoseconds from its start.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoEvent {
    pub t: u64,
    pub kind: ScreenVideoEventKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub panel: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pixel_size: Option<ScreenPixelSize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub geometry: Option<ScreenGeometry>,
    /// With `geometry`: clockwise quarter turns that bring the lit panel's recorded buffer upright
    /// (as the interface draws), so an export never re-derives the provider's buffer layout.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upright_quarter_turns: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<ScreenVideoAction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub microphone: Option<MicrophoneEvent>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        serialize_with = "optional_number"
    )]
    pub hinge_angle_degrees: Option<f64>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        serialize_with = "optional_numbers"
    )]
    pub rotation: Option<Vec<f64>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        serialize_with = "optional_number"
    )]
    pub fold_turn_share: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speech: Option<ScreenVideoSpeech>,
}

impl ScreenVideoEvent {
    /// An event with nothing but its instant and kind; set the rest on the value.
    pub fn new(t: u64, kind: ScreenVideoEventKind) -> Self {
        Self {
            t,
            kind,
            panel: None,
            file: None,
            pixel_size: None,
            geometry: None,
            upright_quarter_turns: None,
            action: None,
            microphone: None,
            hinge_angle_degrees: None,
            rotation: None,
            fold_turn_share: None,
            speech: None,
        }
    }
}

/// Where a phrase came from, as the reader tells it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenVideoSpeechOrigin {
    Element,
    Announcement,
    System,
}

impl ScreenVideoSpeechOrigin {
    pub const ALL: [Self; 3] = [Self::Element, Self::Announcement, Self::System];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Element => "element",
            Self::Announcement => "announcement",
            Self::System => "system",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// A phrase the screen reader said during a video, as the device told it: nothing here is
/// estimated. `t` of its event is when the voice began it (or, on a device that does not tell,
/// when the reader asked to say it).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoSpeech {
    pub text: String,
    /// Nanoseconds from the video's start to when the voice stopped it; `None` when the device
    /// does not tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_t: Option<u64>,
    /// True when the reader cut it short; `None` when the device does not tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
    /// The reader's id for one piece of feedback, shared by its phrases (an element's name and its
    /// role); `None` when the reader does not give one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<ScreenVideoSpeechOrigin>,
}

/// The same event the device's microphone history reports. Timestamp is Unix time in seconds; the
/// timeline also records the offset on the video's monotonic clock.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MicrophoneEvent {
    pub source: String,
    pub kind: String,
    #[serde(serialize_with = "number")]
    pub timestamp: f64,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        serialize_with = "optional_number"
    )]
    pub duration: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_name: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenVideoDriver {
    /// A person, through the mirror.
    Human,
    /// An agent or a script, through the CLI, MCP or REST.
    Agent,
}

impl ScreenVideoDriver {
    pub const ALL: [Self; 2] = [Self::Human, Self::Agent];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Human => "human",
            Self::Agent => "agent",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScreenVideoPoint {
    #[serde(serialize_with = "number")]
    pub x: f64,
    #[serde(serialize_with = "number")]
    pub y: f64,
    /// Milliseconds from the action's start.
    pub ms: u64,
}

impl ScreenVideoPoint {
    /// `x` and `y` keep six decimals: a millionth of the screen, far under a pixel.
    pub fn new(x: f64, y: f64, ms: u64) -> Self {
        let rounded = |v: f64| (v * 1_000_000.0).round() / 1_000_000.0;
        Self {
            x: rounded(x),
            y: rounded(y),
            ms,
        }
    }
}

/// An input action as the export shows it: where it touched (normalized 0...1, upright as the
/// interface draws), how it moved and who drove it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenVideoAction {
    /// `tap`, `doubleTap`, `longPress`, `swipe`, `drag`, `type`, `key`, `home`, `back`, …
    pub name: String,
    pub driver: ScreenVideoDriver,
    pub points: Vec<ScreenVideoPoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

/// Object keys in order, so a line reads the same whatever built it.
fn sorted(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut entries: Vec<_> = map.into_iter().collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            Value::Object(entries.into_iter().map(|(k, v)| (k, sorted(v))).collect())
        }
        Value::Array(values) => Value::Array(values.into_iter().map(sorted).collect()),
        other => other,
    }
}

/// The video's timeline file: one JSON event per line, appended as they happen, so a crash keeps
/// every event written before it. Events from the provider (segments, geometry) and from the
/// daemon (actions) share the process's monotonic clock.
pub struct ScreenVideoTimeline {
    path: PathBuf,
    started_at_monotonic_nanoseconds: u64,
    file: Mutex<Option<File>>,
}

impl ScreenVideoTimeline {
    pub fn new(
        path: impl Into<PathBuf>,
        started_at_monotonic_nanoseconds: u64,
    ) -> TrailResult<Self> {
        let path = path.into();
        let file = File::create(&path).map_err(|_| {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The video timeline could not be created.",
            )
            .detail("file", name.into_owned())
        })?;
        Ok(Self {
            path,
            started_at_monotonic_nanoseconds,
            file: Mutex::new(Some(file)),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn started_at_monotonic_nanoseconds(&self) -> u64 {
        self.started_at_monotonic_nanoseconds
    }

    /// Nanoseconds from the video's start to `monotonic_nanoseconds` (zero before it).
    pub fn offset(&self, monotonic_nanoseconds: u64) -> u64 {
        monotonic_nanoseconds.saturating_sub(self.started_at_monotonic_nanoseconds)
    }

    fn file(&self) -> MutexGuard<'_, Option<File>> {
        self.file.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Appends an event; a timeline that cannot be written logs and drops it, never the video.
    pub fn append(&self, event: &ScreenVideoEvent) {
        let line = serde_json::to_value(event).and_then(|v| serde_json::to_vec(&sorted(v)));
        let mut line = match line {
            Ok(line) => line,
            Err(error) => {
                LOG.debug(
                    "Video event could not be encoded",
                    &[("cause", LogValue::error(&error))],
                );
                return;
            }
        };
        line.push(b'\n');
        if let Some(file) = self.file().as_mut()
            && let Err(error) = file.write_all(&line)
        {
            LOG.debug(
                "Video event could not be written",
                &[("cause", LogValue::error(&error))],
            );
        }
    }

    /// A closed timeline takes no more events.
    pub fn is_closed(&self) -> bool {
        self.file().is_none()
    }

    pub fn close(&self) {
        // Closing a file reports no error here; writes were already reported as they failed.
        *self.file() = None;
    }
}

/// Stops one recording.
pub type ScreenVideoStop =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = ScreenVideoMedia> + Send>> + Send + Sync>;

/// A video being recorded on a Session: stopping it closes its files and releases its hold on the
/// Session's screen.
#[derive(Clone)]
pub struct ScreenVideo {
    pub clip_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub timeline: Arc<ScreenVideoTimeline>,
    /// Nanoseconds from the video's start to the first picture of this recording: zero, unless it
    /// continues one.
    pub start_nanoseconds: u64,
    pub ending: Arc<ScreenVideoEnding>,
    pub stop_operation: ScreenVideoStop,
}

impl ScreenVideo {
    /// Waits until the video ends: why, if it ended before `stop()` (its Session was retired, the
    /// stream was lost, the screen was taken, a file could not be written), or `None` when it was
    /// stopped.
    pub async fn termination(&self) -> Option<ScreenVideoTermination> {
        self.ending.value().await
    }

    pub async fn stop(&self) -> ScreenVideoMedia {
        (self.stop_operation)().await
    }
}
