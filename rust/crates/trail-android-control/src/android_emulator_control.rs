//! What Trail asks of a running Emulator, and the values it answers with.

use async_trait::async_trait;
use bytes::Bytes;
use std::collections::BTreeMap;
use std::path::Path;
use std::time::SystemTime;
use trail_base::{Buffering, ThrowingEventStream, TrailError, TrailResult};
use trail_logging::LogValue;

use crate::android_emulator_control_log::LOG;

/// One Mac camera as the Emulator's gRPC `getHostCameras` reports it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorHostCamera {
    /// The AVFoundation unique ID: stable across boots and plugs, and the argument the
    /// environment scene takes (`webcam:<id>`).
    pub id: String,
    pub name: String,
}

/// The calls Trail makes on a running Emulator's gRPC endpoint.
#[async_trait]
pub trait AndroidEmulatorControlling: Send + Sync {
    /// `environment.ini` as the Emulator renders it now.
    async fn environment(&self) -> TrailResult<BTreeMap<String, String>>;
    /// Replaces `environment.ini` and reloads the scene, live, even while a camera is open.
    async fn set_environment(&self, environment: BTreeMap<String, String>) -> TrailResult<()>;
    async fn host_cameras(&self) -> TrailResult<Vec<AndroidEmulatorHostCamera>>;
    /// The GPS fix the device reports now (latitude, longitude in degrees).
    async fn gps_fix(&self) -> TrailResult<(f64, f64)>;
    /// Sets the GPS fix the device reports (asynchronous on the Emulator: the guest samples at 1 Hz).
    async fn set_gps_fix(&self, latitude: f64, longitude: f64) -> TrailResult<()>;
    /// Touches (`touching`) or lifts the finger of the registered fingerprint `finger_id`.
    async fn send_fingerprint(&self, finger_id: i64, touching: bool) -> TrailResult<()>;
    /// Overrides one sensor (`Acceleration`: x, y, z in m/s²); asynchronous on the Emulator.
    async fn set_sensor(&self, sensor: AndroidEmulatorSensor, values: Vec<f32>) -> TrailResult<()>;
    /// The sensor's current value, read on the host.
    async fn sensor_values(&self, sensor: AndroidEmulatorSensor) -> TrailResult<Vec<f32>>;
    /// Version, uptime, boot completion and heartbeat of the Emulator.
    async fn status(&self) -> TrailResult<AndroidEmulatorStatus>;
    /// The guest's logcat as it is written, one entry per line. The stream ends when the consumer
    /// drops it or the endpoint goes away.
    fn logcat(&self) -> ThrowingEventStream<AndroidEmulatorLogcatEntry, TrailError>;
    /// The guest's sound in real time (48 kHz stereo signed 16-bit PCM at the device volume). The
    /// stream ends when the consumer drops it or the endpoint goes away.
    fn audio_packets(&self) -> ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError>;
}

/// A sensor the Emulator lets Trail read and override (`SensorValue.SensorType`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorSensor {
    Acceleration,
    Gyroscope,
    MagneticField,
    Orientation,
    Temperature,
    Proximity,
    Light,
    Pressure,
    Humidity,
    HeartRate,
}

/// What `getStatus` reports about a running Emulator.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorStatus {
    pub version: String,
    /// Milliseconds the Emulator has been running.
    pub uptime_milliseconds: u64,
    pub booted: bool,
    /// Increments about once a second while the guest runs.
    pub heartbeat: u64,
}

/// One block of the guest's sound: 48 kHz stereo signed 16-bit little-endian PCM.
/// `timestamp_microseconds` is the Emulator's own clock (continuous across packets), unrelated to
/// the host's.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorAudioPacket {
    pub pcm: Bytes,
    pub timestamp_microseconds: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorLogcatLevel {
    Unknown,
    Verbose,
    Debug,
    Info,
    Warning,
    Error,
    Fatal,
    Silent,
}

/// One logcat line of the guest, parsed from its `threadtime` form
/// (`MM-DD HH:MM:SS.mmm  PID  TID L TAG: message`). A line that does not parse (a buffer banner)
/// keeps its text as `message` with an unknown level.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorLogcatEntry {
    /// Guest wall-clock time as logcat prints it, `MM-DD HH:MM:SS.mmm` (no year, guest time zone).
    pub timestamp: Option<String>,
    pub process_id: Option<u32>,
    pub thread_id: Option<u32>,
    pub level: AndroidEmulatorLogcatLevel,
    pub tag: String,
    pub message: String,
}

impl AndroidEmulatorLogcatEntry {
    /// Parses one `threadtime` line; never fails.
    pub fn from_threadtime_line(line: &str) -> Self {
        Self::parse_threadtime(line).unwrap_or_else(|| Self {
            timestamp: None,
            process_id: None,
            thread_id: None,
            level: AndroidEmulatorLogcatLevel::Unknown,
            tag: String::new(),
            message: line.to_owned(),
        })
    }

    fn parse_threadtime(line: &str) -> Option<Self> {
        // Five space-separated columns (runs of spaces count once), then the rest.
        let mut rest = line;
        let mut fields = [""; 5];
        for field in &mut fields {
            (*field, rest) = rest.trim_start_matches(' ').split_once(' ')?;
        }
        let [date, time, pid, tid, level] = fields;
        if date.chars().count() != 5 || !date.contains('-') || time.chars().count() != 12 || !time.contains(':') {
            return None;
        }
        let (process_id, thread_id) = (pid.parse().ok()?, tid.parse().ok()?);
        if level.chars().count() != 1 {
            return None;
        }
        let (tag, message) = rest.split_once(": ").or_else(|| rest.split_once(':'))?;
        let level = match level {
            "V" => AndroidEmulatorLogcatLevel::Verbose,
            "D" => AndroidEmulatorLogcatLevel::Debug,
            "I" => AndroidEmulatorLogcatLevel::Info,
            "W" => AndroidEmulatorLogcatLevel::Warning,
            "E" => AndroidEmulatorLogcatLevel::Error,
            "F" => AndroidEmulatorLogcatLevel::Fatal,
            "S" => AndroidEmulatorLogcatLevel::Silent,
            _ => AndroidEmulatorLogcatLevel::Unknown,
        };
        Some(Self {
            timestamp: Some(format!("{date} {time}")),
            process_id: Some(process_id),
            thread_id: Some(thread_id),
            level,
            tag: tag.trim_matches(|c: char| c.is_whitespace() && !is_newline(c)).to_owned(),
            message: message.to_owned(),
        })
    }
}

pub(crate) fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Pixel layout of a frame the Emulator composites on the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorScreenPixelFormat {
    /// 3 bytes per pixel.
    Rgb888,
    /// 4 bytes per pixel.
    Rgba8888,
    /// An encoded PNG; CPU-heavy on the Emulator side, meant for single shots.
    Png,
}

impl AndroidEmulatorScreenPixelFormat {
    pub const fn bytes_per_pixel(self) -> Option<usize> {
        match self {
            Self::Rgb888 => Some(3),
            Self::Rgba8888 => Some(4),
            Self::Png => None,
        }
    }
}

/// The coarse device orientation the Emulator rotated a frame by.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorScreenRotation {
    Portrait,
    Landscape,
    ReversePortrait,
    ReverseLandscape,
}

/// One frame of a display as the Emulator composited it on the host. Unlike any capture inside
/// the guest (screencap, MediaProjection), it includes FLAG_SECURE windows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidEmulatorScreenFrame {
    pub format: AndroidEmulatorScreenPixelFormat,
    /// 0×0 while the display is inactive.
    pub width: u32,
    pub height: u32,
    /// Raw formats are tightly packed, rows top-down: Emulator 37.2 sends them top-down although
    /// the proto comment says bottom-up (checked against a saved frame).
    pub pixels: Bytes,
    /// Monotonic within a stream; gaps are frames the Emulator dropped.
    pub sequence: u32,
    /// Unix time in microseconds when the Emulator estimates the guest produced the frame.
    pub produced_at_microseconds: u64,
    pub rotation: AndroidEmulatorScreenRotation,
    /// When this process finished receiving the frame.
    pub received_at: SystemTime,
}

impl AndroidEmulatorScreenFrame {
    pub fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0 || self.pixels.is_empty()
    }
}

/// The host-side screen of a running Emulator, read over its gRPC endpoint.
#[async_trait]
pub trait AndroidEmulatorScreenCapturing: Send + Sync {
    /// One frame scaled to fit `maximum_width`×`maximum_height` (aspect kept; 0 means the
    /// display's own size; never larger than the display).
    async fn screenshot(
        &self,
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
    ) -> TrailResult<AndroidEmulatorScreenFrame>;

    /// Frames as the guest posts them; the Emulator does not resend an unchanged screen. The
    /// stream ends when the consumer drops it or the endpoint goes away.
    ///
    /// `shared_memory_handle` (`file:///…`, owned by the caller) asks the Emulator to write each
    /// frame into that file instead of the message: frames then arrive with empty `pixels` and the
    /// caller reads the file. Shared memory won the measurement against in-message frames.
    fn screen_frames(
        &self,
        format: AndroidEmulatorScreenPixelFormat,
        maximum_width: i64,
        maximum_height: i64,
        display: i64,
        shared_memory_handle: Option<&str>,
        buffering: Buffering,
    ) -> ThrowingEventStream<AndroidEmulatorScreenFrame, TrailError>;
}

/// One finger in an Emulator touch event: a position on the display in its pixels, held while
/// `pressure` is non-zero. `identifier` tracks the finger across events.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidEmulatorTouch {
    pub x: i64,
    pub y: i64,
    pub identifier: i64,
    pub pressure: i64,
}

/// A key the Emulator injects as the device's keyboard would.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorKey {
    /// A w3c `KeyboardEvent.key` value pressed and released: "Enter", "Backspace", "Tab",
    /// "Escape", " ", "ArrowUp"…, and Android's "GoHome", "GoBack", "AppSwitch".
    Press(String),
    /// The key's down edge alone: a held hardware button stays down until its `Up`.
    Down(String),
    /// The key's up edge.
    Up(String),
    /// Characters typed one key press each; printable ASCII translates reliably.
    Text(String),
}

/// Touch and key input injected by the Emulator itself, below the guest: it reaches the lock
/// screen and the boot, where no Trail process runs in the guest.
#[async_trait]
pub trait AndroidEmulatorInputting: Send + Sync {
    /// The space `send_touch`'s coordinates are in; `None` when the Emulator's configuration could
    /// not be read.
    fn touch_panel(&self) -> Option<AndroidEmulatorTouchPanel>;
    /// False when the Emulator runs without a hardware keyboard ([`AndroidEmulatorHardwareKeyboard`]).
    fn has_hardware_keyboard(&self) -> bool;
    async fn send_touch(&self, touches: &[AndroidEmulatorTouch], display: i64) -> TrailResult<()>;
    async fn send_key(&self, key: AndroidEmulatorKey) -> TrailResult<()>;
}

/// The coordinate space of the Emulator's `sendTouch`: its configured panel (`hw.lcd.width` x
/// `hw.lcd.height`, natural orientation), which the guest's touchscreen then stretches over the
/// panel that is lit. The two differ on a folded foldable: the cover is lit, `hw.lcd` is the inner
/// panel. Measured on Emulator 37.2 with a Pixel 10 Pro Fold folded: a touch sent in the cover's
/// own pixels (1080 x 2364) landed at x * 1080 / 2076 and y * 2364 / 2152 (`hw.lcd` 2076 x 2152).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidEmulatorTouchPanel {
    pub width: i64,
    pub height: i64,
}

impl AndroidEmulatorTouchPanel {
    /// `None` unless both sides are positive.
    pub fn new(width: i64, height: i64) -> Option<Self> {
        (width > 0 && height > 0).then_some(Self { width, height })
    }

    /// The running Emulator's panel: `hardware-qemu.ini`, which the Emulator writes into the AVD
    /// folder at launch with the configuration it runs (a command-line override included), else
    /// the AVD's `config.ini`. `None` when neither has the panel.
    pub fn read(avd_directory: &Path) -> Option<Self> {
        configuration_files(avd_directory).find_map(|text| Self::parse(&text))
    }

    /// `hw.lcd.width` and `hw.lcd.height` of an Emulator ini (`key = value` or `key=value`).
    pub fn parse(ini: &str) -> Option<Self> {
        let (mut width, mut height) = (None, None);
        for (key, value) in ini_pairs(ini) {
            match key {
                "hw.lcd.width" => width = value.parse().ok(),
                "hw.lcd.height" => height = value.parse().ok(),
                _ => {}
            }
        }
        Self::new(width?, height?)
    }
}

/// Whether an Emulator plays sound at all: `hw.audioOutput` of the configuration it runs. With it
/// off the guest has no audio device, TalkBack is silent on the host and `streamAudio` has nothing
/// to send.
pub struct AndroidEmulatorAudioOutput;

impl AndroidEmulatorAudioOutput {
    /// `hw.audioOutput` of the running Emulator ([`AndroidEmulatorHardwareSetting`]). `None` when
    /// neither ini says (the Emulator's default is on).
    pub fn is_on(avd_directory: &Path) -> Option<bool> {
        AndroidEmulatorHardwareSetting::flag("hw.audioOutput", avd_directory)
    }

    /// `hw.audioOutput` of an Emulator ini.
    pub fn parse(ini: &str) -> Option<bool> {
        AndroidEmulatorHardwareSetting::flag_in("hw.audioOutput", ini)
    }
}

/// Whether an Emulator has a hardware keyboard: `hw.keyboard` of the configuration it runs.
/// TalkBack takes its keyboard commands from a hardware keyboard only; without one it ignores
/// them, moving nothing and saying nothing (measured, API 36).
pub struct AndroidEmulatorHardwareKeyboard;

impl AndroidEmulatorHardwareKeyboard {
    /// `hw.keyboard` of the running Emulator ([`AndroidEmulatorHardwareSetting`]). `None` when
    /// neither ini says.
    pub fn is_on(avd_directory: &Path) -> Option<bool> {
        AndroidEmulatorHardwareSetting::flag("hw.keyboard", avd_directory)
    }
}

/// A yes/no setting of the configuration an Emulator runs.
pub struct AndroidEmulatorHardwareSetting;

impl AndroidEmulatorHardwareSetting {
    /// `key` in `hardware-qemu.ini`, which the Emulator writes into the AVD folder at launch with
    /// the configuration it runs (a command-line override included), else in the AVD's
    /// `config.ini`. `None` when neither says.
    pub fn flag(key: &str, avd_directory: &Path) -> Option<bool> {
        configuration_files(avd_directory).find_map(|text| Self::flag_in(key, &text))
    }

    /// `key` of an Emulator ini (`key = value` or `key=value`; `yes`/`no`, `true`/`false`).
    pub fn flag_in(key: &str, ini: &str) -> Option<bool> {
        let (_, value) = ini_pairs(ini).find(|(name, _)| *name == key)?;
        match value.to_lowercase().as_str() {
            "yes" | "true" => Some(true),
            "no" | "false" => Some(false),
            _ => None,
        }
    }
}

/// The text of the configuration files that exist, the running configuration first.
fn configuration_files(avd_directory: &Path) -> impl Iterator<Item = String> {
    ["hardware-qemu.ini", "config.ini"].into_iter().filter_map(|name| {
        std::fs::read_to_string(avd_directory.join(name))
            .inspect_err(|error| {
                if error.kind() != std::io::ErrorKind::NotFound {
                    LOG.debug(
                        "android_emulator_configuration_unreadable",
                        &[("file", LogValue::public(name)), ("cause", LogValue::private(error))],
                    );
                }
            })
            .ok()
    })
}

/// `key=value` lines, trimmed; a line without something on both sides of `=` is not one.
fn ini_pairs(ini: &str) -> impl Iterator<Item = (&str, &str)> {
    ini.split(is_newline)
        .filter_map(|line| line.split_once('='))
        .filter(|(key, value)| !key.is_empty() && !value.is_empty())
        .map(|(key, value)| (key.trim(), value.trim()))
}
