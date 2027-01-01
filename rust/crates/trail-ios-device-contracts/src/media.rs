//! The media server of the device: its streams, the screen stream and the device's sound.

use std::sync::Arc;

use async_trait::async_trait;
use bytes::Bytes;
use trail_stream::ScreenStreamCodec;

/// One stream the iPhone's media server lists, with the client session it was started for.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceMediaStream {
    /// Lowercase UUID of the client session that started the stream; `None` when the server did not
    /// say (never ours).
    pub client_session_id: Option<String>,
    pub remote_ssrc: Option<u32>,
    pub payload_type: Option<i64>,
}

impl IosDeviceMediaStream {
    pub fn new(client_session_id: Option<&str>, remote_ssrc: Option<u32>, payload_type: Option<i64>) -> Self {
        Self { client_session_id: client_session_id.map(str::to_lowercase), remote_ssrc, payload_type }
    }
}

/// What the iPhone's media server runs, read without starting or stopping anything.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceMediaStatus {
    pub running: bool,
    /// Whether the answer listed its streams. `false`: a shape not seen, `streams` says nothing and
    /// `running` is all that is known.
    pub listed: bool,
    pub streams: Vec<IosDeviceMediaStream>,
}

/// Why a media call (status, open, stop, close) did not succeed.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceMediaFailure {
    /// The display service link dropped while the tunnel is alive (or the library did not prove the
    /// tunnel either way). The Session goes on.
    Unavailable(String),
    /// The generation's tunnel is gone (the library's `tunnel: "lost"`, or a closed generation): the
    /// Session is retired.
    TunnelLost(String),
    /// The device answered with an error: nothing was started or stopped by that request.
    Refused(String),
    /// Other sessions' streams prevent stopping ours (`stopAll` would end theirs too).
    Kept(String),
    /// CoreMediaIO capture inside an app bundle requires macOS Camera permission first.
    CameraPermissionRequired(String),
    /// macOS Camera permission was denied or restricted for this app bundle.
    CameraPermissionDenied(String),
    /// The cable's configuration is still changing for CoreMediaIO capture: retry in a moment.
    UsbReconfiguration(String),
    Timeout(String),
    Other(String),
}

impl IosDeviceMediaFailure {
    pub fn message(&self) -> &str {
        match self {
            Self::Unavailable(message)
            | Self::TunnelLost(message)
            | Self::Refused(message)
            | Self::Kept(message)
            | Self::CameraPermissionRequired(message)
            | Self::CameraPermissionDenied(message)
            | Self::UsbReconfiguration(message)
            | Self::Timeout(message)
            | Self::Other(message) => message,
        }
    }
}

impl std::fmt::Display for IosDeviceMediaFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for IosDeviceMediaFailure {}

/// The iOS versions whose USB mirror goes through CoreMediaIO, which needs Camera permission.
pub struct PhysicalDeviceMirroring;

impl PhysicalDeviceMirroring {
    pub const LAST_CORE_MEDIA_IO_MAJOR_VERSION: i64 = 26;
}

/// Visible size of the encoded picture in pixels, the SPS conformance window applied.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDevicePixelSize {
    pub width: i64,
    pub height: i64,
}

/// What an open stream pushes, on the generation's own thread, without being asked.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceStreamEvent {
    /// The HEVC parameter sets (NAL units without length prefix): before the first access unit and
    /// whenever they change. `visible_pixels` is the picture size with the conformance window
    /// applied.
    ParameterSets { vps: Vec<u8>, sps: Vec<u8>, pps: Vec<u8>, visible_pixels: Option<IosDevicePixelSize> },
    /// Pre-built decoder configuration record (`avcC` for H.264, `hvcC` for HEVC) from a zero-copy
    /// compressed stream such as CoreMediaIO on iOS 26.
    CodecConfiguration { codec: ScreenStreamCodec, data: Vec<u8>, visible_pixels: IosDevicePixelSize },
    /// One access unit as 4-byte length-prefixed NAL units (AVCC); `is_sync` marks a keyframe.
    AccessUnit { data: Bytes, is_sync: bool, rtp_timestamp: u32 },
    /// The sound muxed into a USB screen stream: interleaved stereo signed 16-bit little-endian
    /// PCM at 48 kHz. The first sample's presentation time is on the host clock.
    Pcm { data: Bytes, host_nanoseconds: u64 },
    /// No datagram arrived for a while. The stream may recover; ask for a keyframe.
    Stalled(String),
    /// The tunnel closed or the receive failed: the stream is over.
    Ended(String),
    /// A best-effort step failed; for the debug log.
    Issue(String),
}

pub type IosDeviceStreamEventHandler = Arc<dyn Fn(IosDeviceStreamEvent) + Send + Sync>;

/// What the device answered when the stream opened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceStreamInfo {
    pub payload_type: Option<i64>,
    pub ssrc: Option<u32>,
    pub remote_ssrc: Option<u32>,
}

/// The one screen stream of a generation: video, plus the device's sound while a recording asks for
/// it (any media session also holds the iPhone microphone, so the video lives only while the mirror
/// or a recording is visible, and the sound only while a recording with sound runs).
#[async_trait]
pub trait IosDeviceStream: Send + Sync {
    /// Asks the device for a keyframe; repeated requests are coalesced by the library.
    fn request_keyframe(&self);

    /// Adds the device's sound to this stream's client session, without restarting the video.
    /// `events` is called from the generation's own thread until the sound's `close()` returns; it
    /// must not block. `Refused`: the device answered with an error, nothing started. CoreMediaIO
    /// already sends PCM with the pictures and needs no separate sound stream.
    async fn open_audio(
        &self,
        events: IosDeviceAudioEventHandler,
    ) -> Result<Arc<dyn IosDeviceAudioStream>, IosDeviceMediaFailure> {
        let _ = events;
        Err(IosDeviceMediaFailure::Other("This screen stream carries no device sound.".into()))
    }

    /// Ends the receive path, then stops only this client session's streams on the device (the sound
    /// too, whose events end with `Ended`). No event is delivered after it returns. Fails when the
    /// stop is not confirmed.
    async fn close(&self) -> Result<(), IosDeviceMediaFailure>;
}

/// What the sound stream pushes, on the generation's own thread.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceAudioEvent {
    /// One raw AAC-ELD access unit. `host_nanoseconds` is the host uptime (`CLOCK_UPTIME_RAW`) of its
    /// first sample; `filled` marks silence put in place of packets that never arrived.
    Unit { data: Bytes, rtp_timestamp: u32, host_nanoseconds: u64, filled: bool },
    /// No datagram arrived for a while; the stream may recover (the gap is filled with silence).
    Stalled(String),
    /// The tunnel closed, or the screen stream closed: no more units.
    Ended(String),
    /// A best-effort step failed; for the debug log.
    Issue(String),
}

pub type IosDeviceAudioEventHandler = Arc<dyn Fn(IosDeviceAudioEvent) + Send + Sync>;

/// The format of the device's sound, as the library assumes it: the negotiation does not name the
/// codec.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceAudioFormat {
    pub sample_rate: i64,
    pub channels: i64,
    pub frames_per_packet: i64,
    /// AAC-ELD AudioSpecificConfig.
    pub audio_specific_config: Vec<u8>,
    /// The sound stream's name on the phone, when it gave one.
    pub remote_ssrc: Option<u32>,
}

/// The device's sound beside an open screen stream.
#[async_trait]
pub trait IosDeviceAudioStream: Send + Sync {
    fn format(&self) -> &IosDeviceAudioFormat;

    /// Ends the receive path, then stops only the sound stream on the device (the video goes on).
    /// Idempotent; no event is delivered after it returns. Fails when the stop is not confirmed.
    async fn close(&self) -> Result<(), IosDeviceMediaFailure>;
}

/// The screen of the device as lockdown reports it: pixels (portrait) and the point scale. A value
/// the device did not give is `None`.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceDisplayInfo {
    pub width_pixels: Option<i64>,
    pub height_pixels: Option<i64>,
    pub scale: Option<f64>,
    /// Why a value is missing (a lockdown read failed or was not a number); for the debug log.
    pub issues: Vec<String>,
}
