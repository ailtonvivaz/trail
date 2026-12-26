//! Screen mirror of a physical iPhone over `com.apple.coredevice.displayservice` (I1-d): video, plus the
//! device's sound while a recording asks for it (device-audio T7). Any media session, even audio only,
//! holds the iPhone microphone, so the video lives only while the mirror (or a recording) is visible and
//! is always stopped on close, and the sound stream lives only while a recording with sound runs: it
//! is added to the running video's client session (`CoreDeviceSystemAudio`, mode 6) and stopped by name on
//! its own, leaving the video running.
//!
//! Mechanism lives here, policy in the daemon (read the status, clean our own orphans, refuse
//! another client's streams). Everything runs on the generation's thread and its current-thread
//! runtime, beside the tunnel: the display-service XPC link is driven inline by the generation's
//! media actor (`run_media`), a future the serve loop polls beside its other work; the RTP receive loop is a task spawned on that same runtime.
//!
//! The vendored `DisplayServiceClient::stop_media_stream` sends `stopAll`, which also ends other
//! sessions' streams (Device Hub's, the recorder's); the stop here only names our own client session's
//! streams (by `RemoteSSRC`) and uses `stopAll` only when nothing else runs.
//!
//! Code adapted from iphone-cli `src/device/media.rs` (MIT): the CoreDevice request builder, the
//! "link taken out while a request is on it" rule, and the stop algorithm (`next_stop`, `streams_of`,
//! `remote_ssrc`). See LICENSES.md.

use std::borrow::Cow;
use std::ffi::{CStr, c_char, c_void};
use std::sync::Arc;
use std::time::Duration;

use idevice::core_device::{
    CallInfoBlob, HevcAccessUnitAssembler, HevcDepacketizerEvent, ReportBlock, RtpPacket, SenderReport,
    build_keyframe_request, build_liveness, build_screen_audio_offer, build_screen_video_offer, build_start_audio_parameters,
    build_start_video_parameters, is_rtcp, parse_screen_video_answer,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::{AdapterHandle, UdpSocketHandle};
use idevice::xpc::{Dictionary, XPCObject};
use idevice::{IdeviceError, ReadWrite, RemoteXpcClient, RsdService};
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::Instant;

use crate::generation::{EventSink, Failure, Request, TrailIDeviceGeneration, TunnelProbe, submit};
use crate::json_string;
use crate::tools::{Probed, drops_link, probed_error_value};

const FEATURE_START: &str = "com.apple.coredevice.feature.startmediastream";
const FEATURE_STOP: &str = "com.apple.coredevice.feature.stopmediastream";
const ACTION_STOP: &str = "com.apple.coredevice.action.mediastreamstop";
const FEATURE_STATUS: &str = "com.apple.coredevice.feature.getmediastreamserverstatus";
/// The CoreDevice version the requests claim, as the device library sends it.
const CORE_DEVICE_VERSION: [u64; 2] = [629, 3];
/// What the controller says it supports. Xcode's device window sends 140.
const CLIENT_SUPPORTED_FEATURES: u64 = 140;
const VIDEO_SENDER_PORT: u16 = 50001;
/// Where the device sends the sound from (S3a: its own UDP port in the tunnel).
const AUDIO_SENDER_PORT: u16 = 50000;
/// The sound's format, measured in S3a (the negotiation's answer does not name the codec): AAC-ELD, stereo,
/// 48 kHz, one 480-frame access unit (10 ms) per RTP packet, the RTP clock at the sample rate.
const AUDIO_SAMPLE_RATE: u32 = 48_000;
const AUDIO_CHANNELS: u32 = 2;
const AUDIO_FRAMES_PER_PACKET: u32 = 480;
/// AudioSpecificConfig of that stream (AAC-ELD, 48 kHz, stereo, 480 frames), built by hand in S3a.
const AUDIO_SPECIFIC_CONFIG_HEX: &str = "f8e65000";
/// The device's silent access unit (S3a): what fills packets that never arrived, so the track keeps its length.
const AUDIO_SILENCE: [u8; 4] = [0x00, 0x68, 0x34, 0x00];
/// A gap longer than this (60 s) is not filled with silence: it is reported and the timeline restarts there.
const AUDIO_MAX_FILL_PACKETS: u32 = 6_000;
/// The sound is continuous (silence is sent too, S3a): no datagram for this long is a stall.
const AUDIO_STALL_AFTER: Duration = Duration::from_millis(1500);
const MAIN_DISPLAY_ID: i64 = 1;
/// How long the phone may go on listing streams it was told to stop.
const STOPPING: Duration = Duration::from_millis(1500);
/// Longest wait for one client session's streams to stop.
const STOP_WITHIN: Duration = Duration::from_secs(5);
/// Budget of the status read.
const STATUS_WITHIN: Duration = Duration::from_secs(5);
/// Budget of the `startmediastream` request.
const START_WITHIN: Duration = Duration::from_secs(10);
/// No datagram for this long: the stream stalled. The device keeps sending while it streams to us, a still
/// screen included (no stall in a minute of a still screen, iPhone), so silence this long is
/// another client taking the screen or a broken link; the hub tells the two apart. Short, so a mirror
/// whose screen another app took pauses within about two seconds.
const STALL_AFTER: Duration = Duration::from_millis(1500);
/// The device ends the media session when the receiver sends no RTCP for the session `timeout`: a receiver
/// report goes out this often (the first right after the first datagram), proving the receiver is alive.
const REPORT_EVERY: Duration = Duration::from_secs(1);
/// A keyframe request sent less than this ago swallows the next one.
const KEYFRAME_COALESCE: Duration = Duration::from_millis(200);

/// Stream callback kinds.
pub const STREAM_EVENT_PARAMETER_SETS: i32 = 1;
pub const STREAM_EVENT_ACCESS_UNIT: i32 = 2;
pub const STREAM_EVENT_STALLED: i32 = 3;
pub const STREAM_EVENT_ENDED: i32 = 4;
/// Something best effort failed on the receive path (detail says what); for a debug log, no action.
pub const STREAM_EVENT_ISSUE: i32 = 5;

/// Access-unit flag: the unit is a sync sample (keyframe).
pub const STREAM_FLAG_SYNC: u32 = 1;

/// Sound callback kinds.
pub const AUDIO_EVENT_UNIT: i32 = 1;
pub const AUDIO_EVENT_STALLED: i32 = 2;
pub const AUDIO_EVENT_ENDED: i32 = 3;
/// Something best effort failed on the sound path (detail says what); for a debug log, no action.
pub const AUDIO_EVENT_ISSUE: i32 = 4;

/// Sound unit flag: the unit is silence put in place of packets that never arrived.
pub const AUDIO_FLAG_FILLED: u32 = 1;

/// Called on the generation thread. `data` is valid only during the call. Never called after
/// `trail_idevice_stream_close` returns, nor after a failed open returns. It must not block and must
/// not call back into the library.
pub type TrailIDeviceStreamCallback =
    Option<unsafe extern "C" fn(context: *mut c_void, kind: i32, data: *const u8, len: usize, flags: u32, timestamp: u32)>;

/// Called on the generation thread for the sound stream. `data` is valid only during the call.
/// `host_nanoseconds` is the host uptime (`CLOCK_UPTIME_RAW`) of the unit's first sample. Never called after
/// `trail_idevice_audio_close` returns, nor after a failed open returns. It must not block and must not call
/// back into the library.
pub type TrailIDeviceAudioCallback = Option<
    unsafe extern "C" fn(
        context: *mut c_void,
        kind: i32,
        data: *const u8,
        len: usize,
        flags: u32,
        rtp_timestamp: u32,
        host_nanoseconds: u64,
    ),
>;

// ---------------------------------------------------------------------------------------------
// Errors

#[derive(Debug)]
enum MediaError {
    /// The device answered with a CoreDevice error: nothing was started or stopped by that request.
    Refused(String),
    /// The link failed, or the answer was unreadable.
    Transport(String),
    Timeout(String),
    /// Other sessions' streams prevent `stopAll`.
    Kept(String),
}

impl MediaError {
    fn failure(self) -> Failure {
        match self {
            Self::Refused(message) => ("refused", message),
            Self::Transport(message) => ("unavailable", message),
            Self::Timeout(message) => ("timeout", message),
            Self::Kept(message) => ("kept", message),
        }
    }
}

type MediaResult<T> = Result<T, MediaError>;

// ---------------------------------------------------------------------------------------------
// Display service link and requests

/// One connection to the display service.
struct Link(RemoteXpcClient<Box<dyn ReadWrite>>);

impl RsdService for Link {
    fn rsd_service_name() -> Cow<'static, str> {
        "com.apple.coredevice.displayservice".into()
    }

    async fn from_stream(stream: Box<dyn ReadWrite>) -> Result<Self, IdeviceError> {
        let mut xpc = RemoteXpcClient::new(stream).await?;
        xpc.do_handshake().await?;
        Ok(Self(xpc))
    }
}

struct MediaControl {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    /// Out while a request is on it. A request cut off by a timeout leaves its answer, or half a
    /// message, on the connection, and the next request would read that as its own; such a
    /// connection is never put back, and the next request makes a new one.
    link: Option<Link>,
}

impl MediaControl {
    async fn open_link(&mut self) -> MediaResult<Link> {
        Link::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(|error| MediaError::Transport(format!("display service: {error:?}")))
    }

    /// One CoreDevice invocation.
    async fn invoke(&mut self, feature: &str, input: Dictionary, action: Option<&str>) -> MediaResult<plist::Value> {
        let mut link = match self.link.take() {
            Some(link) => link,
            None => self.open_link().await?,
        };
        link.0
            .send_object(request(feature, input, action), true)
            .await
            .map_err(|error| MediaError::Transport(format!("{error:?}")))?;
        let answer = link.0.recv().await.map_err(|error| MediaError::Transport(format!("{error:?}")))?;
        self.link = Some(link);
        output(answer)
    }

    async fn status(&mut self) -> MediaResult<plist::Value> {
        self.invoke(FEATURE_STATUS, Dictionary::new(), None).await
    }

    /// Stop the streams the phone runs for the client session `id`, and no other session's: by name,
    /// and with `stopAll` only when the phone runs nothing else (see [`next_stop`]).
    async fn stop_session(&mut self, id: &str) -> MediaResult<()> {
        let mut asked = Asked::Nothing;
        // Until when the phone may still list streams it was asked to stop.
        let mut settling = Instant::now();
        loop {
            let status = self.status().await?;
            match next_stop(&status, id, asked) {
                Stop::Done => return Ok(()),
                _ if Instant::now() < settling => tokio::time::sleep(Duration::from_millis(100)).await,
                Stop::Named(ssrcs) => {
                    let mut input = Dictionary::new();
                    input.insert("stopAll".into(), XPCObject::Bool(false));
                    // The phone decodes each as a UInt32 and refuses an int64.
                    input.insert(
                        "identifiers".into(),
                        XPCObject::Array(ssrcs.iter().map(|ssrc| XPCObject::UInt64(u64::from(*ssrc))).collect()),
                    );
                    let stopped = self.invoke(FEATURE_STOP, input, Some(ACTION_STOP)).await;
                    if let Err(error) = &stopped {
                        // Retried by the loop (the status is read again); the cause is kept for diagnosis.
                        eprintln!("media stop by name failed for session {id}, asking again: {error:?}");
                    }
                    asked = Asked::ByName;
                    settling = Instant::now() + if stopped.is_ok() { STOPPING } else { Duration::ZERO };
                }
                Stop::All => {
                    let mut all = Dictionary::new();
                    all.insert("stopAll".into(), XPCObject::Bool(true));
                    self.invoke(FEATURE_STOP, all, Some(ACTION_STOP)).await?;
                    asked = Asked::All;
                    settling = Instant::now() + STOPPING;
                }
                Stop::Unlisted => {
                    return Err(MediaError::Kept(format!(
                        "the media status did not list streams, so session {id} was not stopped (it ends by its device-side timeout)"
                    )));
                }
                Stop::Kept { others } => {
                    return Err(MediaError::Kept(format!(
                        "the phone kept the streams of session {id} ({others} stream(s) of other sessions run)"
                    )));
                }
            }
        }
    }

    /// Stop the streams of session `id` within `STOP_WITHIN`.
    async fn stop_bounded(&mut self, id: &str) -> MediaResult<()> {
        match tokio::time::timeout(STOP_WITHIN, self.stop_session(id)).await {
            Ok(result) => result,
            Err(_) => Err(MediaError::Timeout(format!("no answer within {} s", STOP_WITHIN.as_secs()))),
        }
    }

    /// Stop only the streams `ssrcs` of session `id` (the sound beside a running video): by name, and never
    /// `stopAll`, which would end the video too. Done when the phone no longer lists them.
    async fn stop_streams(&mut self, id: &str, ssrcs: &[u32]) -> MediaResult<()> {
        let mut asked = false;
        let mut settling = Instant::now();
        loop {
            let status = self.status().await?;
            if status.as_dictionary().and_then(|d| d.get("sessions")).and_then(|v| v.as_array()).is_none() {
                return Err(MediaError::Kept(format!(
                    "the media status did not list streams, so stream(s) {ssrcs:?} of session {id} were not confirmed stopped"
                )));
            }
            let listed = streams_of(&status, id).into_iter().flatten().any(|ssrc| ssrcs.contains(&ssrc));
            if !listed {
                return Ok(());
            }
            if Instant::now() < settling {
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
            if asked {
                return Err(MediaError::Kept(format!(
                    "the phone kept stream(s) {ssrcs:?} of session {id} after a stop by name (they end with the session)"
                )));
            }
            let mut input = Dictionary::new();
            input.insert("stopAll".into(), XPCObject::Bool(false));
            // The phone decodes each as a UInt32 and refuses an int64.
            input.insert(
                "identifiers".into(),
                XPCObject::Array(ssrcs.iter().map(|ssrc| XPCObject::UInt64(u64::from(*ssrc))).collect()),
            );
            self.invoke(FEATURE_STOP, input, Some(ACTION_STOP)).await?;
            asked = true;
            settling = Instant::now() + STOPPING;
        }
    }

    /// [`Self::stop_streams`] within `STOP_WITHIN`.
    async fn stop_streams_bounded(&mut self, id: &str, ssrcs: &[u32]) -> MediaResult<()> {
        match tokio::time::timeout(STOP_WITHIN, self.stop_streams(id, ssrcs)).await {
            Ok(result) => result,
            Err(_) => Err(MediaError::Timeout(format!("no answer within {} s", STOP_WITHIN.as_secs()))),
        }
    }
}

/// A CoreDevice invocation of `feature`, built the way the device library builds it.
fn request(feature: &str, input: Dictionary, action: Option<&str>) -> Dictionary {
    let mut version = Dictionary::new();
    version.insert("originalComponentsCount".into(), XPCObject::Int64(CORE_DEVICE_VERSION.len() as i64));
    version.insert("components".into(), XPCObject::Array(CORE_DEVICE_VERSION.map(XPCObject::UInt64).to_vec()));
    version.insert("stringValue".into(), XPCObject::String(CORE_DEVICE_VERSION.map(|c| c.to_string()).join(".")));
    let mut req = Dictionary::new();
    req.insert("CoreDevice.CoreDeviceDDIProtocolVersion".into(), XPCObject::Int64(if action.is_some() { 2 } else { 0 }));
    req.insert("CoreDevice.action".into(), XPCObject::Dictionary(Dictionary::new()));
    req.insert("CoreDevice.coreDeviceVersion".into(), XPCObject::Dictionary(version));
    req.insert("CoreDevice.deviceIdentifier".into(), XPCObject::String(uuid::Uuid::new_v4().to_string()));
    req.insert("CoreDevice.featureIdentifier".into(), XPCObject::String(feature.into()));
    req.insert("CoreDevice.input".into(), XPCObject::Dictionary(input));
    req.insert("CoreDevice.invocationIdentifier".into(), XPCObject::String(uuid::Uuid::new_v4().to_string()));
    if let Some(action) = action {
        req.insert("CoreDevice.actionIdentifier".into(), XPCObject::String(action.into()));
    }
    req
}

/// The output of a CoreDevice invocation's answer, or its error.
fn output(answer: plist::Value) -> MediaResult<plist::Value> {
    let mut res = answer
        .into_dictionary()
        .ok_or_else(|| MediaError::Transport("the answer is not a dictionary".to_string()))?;
    match res.remove("CoreDevice.output") {
        Some(out) => Ok(out),
        None => Err(MediaError::Refused(format!(
            "{:?}",
            res.get("CoreDevice.error").unwrap_or(&plist::Value::Dictionary(res.clone()))
        ))),
    }
}

fn call_info() -> CallInfoBlob {
    CallInfoBlob {
        call_id: 0,
        client_version: 1,
        device_type: "Mac17,7".into(),
        framework_version: "2205.3.1".into(),
        os_version: "25F71".into(),
        // What the iPhone names this receiver (screen-sharing indicator); without it the device shows an
        // unrelated host name (seen: "plume-6d306c").
        device_name: Some("Trail".into()),
        audio_device_uid: None,
    }
}

// ---------------------------------------------------------------------------------------------
// Status and stop algorithm

/// What the phone was last asked to stop of one client session.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Asked {
    Nothing,
    ByName,
    All,
}

/// The next step in stopping the streams of one client session, from what the phone lists.
#[derive(Debug, PartialEq)]
enum Stop {
    /// The phone runs none of them.
    Done,
    /// Stop these by name.
    Named(Vec<u32>),
    /// They were asked by name (or have none) and are still listed, and nothing else runs: `stopAll`
    /// ends only them.
    All,
    /// The status has no list of streams (a shape not seen): nothing can be told apart, so nothing is stopped.
    /// Unlike iphone-cli, which trusts `stopAll` here, Trail never sends it blind (it could end
    /// Device Hub's or another client's stream); the session dies by its device-side timeout and stays in
    /// the daemon's orphan marker.
    Unlisted,
    /// They are still listed after `stopAll`, or `others` streams of other sessions run, which `stopAll`
    /// would end too: the recorder's video, the input session's audio, or another client's screen view.
    Kept { others: usize },
}

fn next_stop(status: &plist::Value, id: &str, asked: Asked) -> Stop {
    // A status without the list has a shape not seen: no stream can be told apart, and `stopAll` would
    // end other sessions' streams too. Never sent blind (diverges from iphone-cli on purpose).
    if status.as_dictionary().and_then(|d| d.get("sessions")).and_then(|v| v.as_array()).is_none() {
        return Stop::Unlisted;
    }
    let ours = streams_of(status, id);
    if ours.is_empty() {
        return Stop::Done;
    }
    if asked == Asked::Nothing && let Some(ssrcs) = ours.iter().copied().collect::<Option<Vec<u32>>>() {
        return Stop::Named(ssrcs);
    }
    match sessions(status).count() - ours.len() {
        0 if asked != Asked::All => Stop::All,
        others => Stop::Kept { others },
    }
}

fn sessions(status: &plist::Value) -> impl Iterator<Item = &plist::Value> {
    status.as_dictionary().and_then(|d| d.get("sessions")).and_then(|v| v.as_array()).into_iter().flatten()
}

/// The `RemoteSSRC` of a stream, the name the phone stops it by.
fn remote_ssrc(stream: &plist::Value) -> Option<u32> {
    let config = stream_config(stream)?;
    u32::try_from(config.get("RemoteSSRC")?.as_unsigned_integer()?).ok()
}

fn stream_config(stream: &plist::Value) -> Option<&plist::Dictionary> {
    stream.as_dictionary()?.get("connection")?.as_dictionary()?.get("streamConfig")?.as_dictionary()
}

/// The client session a listed stream was started for, lowercase.
fn client_session_id(stream: &plist::Value) -> Option<String> {
    let options = stream.as_dictionary()?.get("connection")?.as_dictionary()?.get("options")?.as_dictionary()?;
    let uuid = options.get("avcMediaStreamOptionClientSessionID")?.as_dictionary()?.get("uuid")?;
    uuid.as_string().map(str::to_lowercase)
}

/// The names of the streams the media server runs for the client session `id`.
fn streams_of(status: &plist::Value, id: &str) -> Vec<Option<u32>> {
    let id = id.to_lowercase();
    sessions(status).filter(|s| client_session_id(s).as_deref() == Some(id.as_str())).map(remote_ssrc).collect()
}

struct StreamEntry {
    client_session_id: Option<String>,
    remote_ssrc: Option<u32>,
    payload_type: Option<u64>,
}

struct MediaStatus {
    running: bool,
    /// Whether the answer carried the list of streams (a shape not seen leaves `streams` empty).
    listed: bool,
    streams: Vec<StreamEntry>,
}

/// Parses the status defensively: what is known is used, the rest is null.
fn parse_status(status: &plist::Value) -> MediaStatus {
    let listed = status.as_dictionary().and_then(|d| d.get("sessions")).and_then(|v| v.as_array()).is_some();
    if !listed {
        let running = status
            .as_dictionary()
            .and_then(|d| ["running", "isRunning", "serverRunning"].iter().find_map(|key| d.get(key)?.as_boolean()))
            .unwrap_or(false);
        return MediaStatus { running, listed, streams: Vec::new() };
    }
    let streams: Vec<StreamEntry> = sessions(status)
        .map(|stream| StreamEntry {
            client_session_id: client_session_id(stream),
            remote_ssrc: remote_ssrc(stream),
            payload_type: stream_config(stream).and_then(|config| {
                ["PayloadType", "payloadType", "RemotePayloadType"].iter().find_map(|key| config.get(key)?.as_unsigned_integer())
            }),
        })
        .collect();
    MediaStatus { running: !streams.is_empty(), listed, streams }
}

fn optional<T: ToString>(value: Option<T>) -> String {
    value.map_or("null".to_string(), |value| value.to_string())
}

fn status_json(status: &MediaStatus) -> String {
    let streams = status
        .streams
        .iter()
        .map(|stream| {
            format!(
                r#"{{"clientSessionId":{},"remoteSsrc":{},"payloadType":{}}}"#,
                stream.client_session_id.as_deref().map_or("null".to_string(), json_string),
                optional(stream.remote_ssrc),
                optional(stream.payload_type),
            )
        })
        .collect::<Vec<_>>()
        .join(",");
    format!(r#"{{"running":{},"listed":{},"streams":[{streams}]}}"#, status.running, status.listed)
}

// ---------------------------------------------------------------------------------------------
// Receive path

/// The stream callback and its context, moved to the receive task. The context is the caller's: it stays
/// valid until `trail_idevice_stream_close` returns, which ends the task first.
#[derive(Clone, Copy)]
pub(crate) struct StreamSink {
    callback: TrailIDeviceStreamCallback,
    context: *mut c_void,
}

// SAFETY: the context is only handed back to the callback; the caller keeps it alive and thread-safe
// until close returns (documented on the C ABI).
unsafe impl Send for StreamSink {}
unsafe impl Sync for StreamSink {}

impl StreamSink {
    fn deliver(&self, kind: i32, data: &[u8], flags: u32, timestamp: u32) {
        if let Some(callback) = self.callback {
            unsafe { callback(self.context, kind, data.as_ptr(), data.len(), flags, timestamp) };
        }
    }

    fn text(&self, kind: i32, detail: &str) {
        self.deliver(kind, detail.as_bytes(), 0, 0);
    }
}

/// State shared between the caller-facing handle and the receive task.
pub(crate) struct StreamShared {
    keyframe: Notify,
}

struct ReceiveState {
    assembler: Option<HevcAccessUnitAssembler>,
    our_ssrc: u32,
    media_ssrc: u32,
    sender_port: u16,
    last_datagram: Instant,
    last_pli: Option<Instant>,
    /// A keyframe request swallowed by the coalescing window: sent when the window ends.
    pending_pli: Option<Instant>,
    /// Reception statistics of the media stream, for the receiver reports.
    stats: ReceptionStats,
    /// Middle 32 bits of the NTP time of the last sender report and when it arrived (for `lsr`/`dlsr`).
    last_sender_report: Option<(u32, Instant)>,
    /// When the next receiver report is due; `None` until the first RTP datagram.
    next_report: Option<Instant>,
    fir_seq: u8,
    emitted_revision: Option<u64>,
}

/// RTP reception statistics (RFC 3550 A.1, without jitter): what a receiver report's block carries.
#[derive(Default)]
struct ReceptionStats {
    base_seq: Option<u16>,
    max_seq: u16,
    cycles: u32,
    received: u32,
    expected_prior: u32,
    received_prior: u32,
}

impl ReceptionStats {
    fn on_packet(&mut self, seq: u16) {
        self.received = self.received.wrapping_add(1);
        if self.base_seq.is_none() {
            self.base_seq = Some(seq);
            self.max_seq = seq;
            return;
        }
        let ahead = seq.wrapping_sub(self.max_seq);
        if ahead != 0 && ahead < 0x8000 {
            // Newer: a sequence number that wrapped past 65535 starts a new cycle.
            if seq < self.max_seq {
                self.cycles += 1;
            }
            self.max_seq = seq;
        }
        // Older (reordered or duplicate) packets leave the highest sequence alone.
    }

    fn extended_highest(&self) -> u32 {
        (self.cycles << 16) | u32::from(self.max_seq)
    }

    fn expected(&self) -> u32 {
        self.base_seq.map_or(0, |base| self.extended_highest().wrapping_sub(u32::from(base)).wrapping_add(1))
    }

    /// The report block for `source_ssrc`; the loss fraction covers the interval since the last block.
    fn block(&mut self, source_ssrc: u32, lsr: u32, dlsr: u32) -> ReportBlock {
        let expected = self.expected();
        let lost_total = expected.saturating_sub(self.received).min(0x00FF_FFFF);
        let expected_interval = expected.wrapping_sub(self.expected_prior);
        let received_interval = self.received.wrapping_sub(self.received_prior);
        self.expected_prior = expected;
        self.received_prior = self.received;
        let lost_interval = expected_interval.saturating_sub(received_interval);
        let fraction_lost = if expected_interval == 0 || lost_interval == 0 {
            0
        } else {
            ((lost_interval << 8) / expected_interval).min(255) as u8
        };
        ReportBlock {
            source_ssrc,
            fraction_lost,
            cumulative_lost: lost_total,
            highest_seq: self.extended_highest(),
            jitter: 0,
            lsr,
            dlsr,
        }
    }
}

/// Delay since the last sender report, in units of 1/65536 s (the `dlsr` field).
fn delay_since_sender_report(elapsed: Duration) -> u32 {
    (elapsed.as_secs_f64() * 65536.0).min(f64::from(u32::MAX)) as u32
}

/// What to do with a keyframe request given when the last PLI went out.
#[derive(Debug, PartialEq)]
enum PliDecision {
    SendNow,
    /// Inside the coalescing window: send one at its end.
    DeferUntil(Instant),
}

fn pli_decision(last: Option<Instant>, now: Instant) -> PliDecision {
    match last {
        Some(sent) if now.saturating_duration_since(sent) < KEYFRAME_COALESCE => {
            PliDecision::DeferUntil(sent + KEYFRAME_COALESCE)
        }
        _ => PliDecision::SendNow,
    }
}

impl ReceiveState {
    async fn send_pli(&mut self, udp: &UdpSocketHandle, sink: &StreamSink, reason: &str) {
        match pli_decision(self.last_pli, Instant::now()) {
            PliDecision::DeferUntil(at) => {
                // Not dropped: a lost request must not leave the receiver waiting for a keyframe.
                self.pending_pli = Some(at);
                return;
            }
            PliDecision::SendNow => {}
        }
        self.pending_pli = None;
        let now = Instant::now();
        self.last_pli = Some(now);
        let block = self.report_block(now);
        self.fir_seq = self.fir_seq.wrapping_add(1);
        // Receiver report + SDES + PLI + FIR: the report inside also counts as the liveness RTCP.
        let packet = build_keyframe_request(self.our_ssrc, &self.cname(), self.media_ssrc, &[block], self.fir_seq);
        self.next_report = Some(now + REPORT_EVERY);
        if let Err(error) = udp.send_to(self.sender_port, packet).await {
            sink.text(STREAM_EVENT_ISSUE, &format!("keyframe request ({reason}) not sent: {error}"));
        }
    }

    fn cname(&self) -> String {
        format!("trail-{:08x}", self.our_ssrc)
    }

    fn report_block(&mut self, now: Instant) -> ReportBlock {
        let (lsr, dlsr) = self.last_sender_report.map_or((0, 0), |(middle, at)| {
            (middle, delay_since_sender_report(now.saturating_duration_since(at)))
        });
        self.stats.block(self.media_ssrc, lsr, dlsr)
    }

    /// Receiver report + SDES: tells the device the receiver is alive (its session timeout is an RTCP timeout).
    async fn send_report(&mut self, udp: &UdpSocketHandle, sink: &StreamSink) {
        let now = Instant::now();
        self.next_report = Some(now + REPORT_EVERY);
        let block = self.report_block(now);
        let packet = build_liveness(self.our_ssrc, &self.cname(), &[block]);
        if let Err(error) = udp.send_to(self.sender_port, packet).await {
            sink.text(STREAM_EVENT_ISSUE, &format!("receiver report not sent: {error}"));
        }
    }

    async fn handle_datagram(&mut self, source_port: u16, data: &[u8], udp: &UdpSocketHandle, sink: &StreamSink) {
        self.last_datagram = Instant::now();
        self.sender_port = source_port;
        if is_rtcp(data) {
            if let Some(report) = SenderReport::parse_first(data) {
                self.last_sender_report = Some((report.ntp_middle, Instant::now()));
            }
            return;
        }
        let Some(packet) = RtpPacket::parse(data) else {
            return;
        };
        if self.media_ssrc == 0 {
            self.media_ssrc = packet.ssrc;
        }
        self.stats.on_packet(packet.sequence_number);
        if self.next_report.is_none() {
            self.next_report = Some(Instant::now());
        }
        let assembler =
            self.assembler.get_or_insert_with(|| HevcAccessUnitAssembler::new(packet.payload_type, packet.ssrc));
        let mut want_keyframe = false;
        for event in assembler.push_packet(&packet) {
            match event {
                HevcDepacketizerEvent::AccessUnit(unit) => {
                    if let Some(sets) = assembler.parameter_sets()
                        && self.emitted_revision != Some(sets.revision)
                    {
                        self.emitted_revision = Some(sets.revision);
                        let packed = pack_parameter_sets(
                            &sets.video_parameter_set,
                            &sets.sequence_parameter_set,
                            &sets.picture_parameter_set,
                        );
                        // `flags` / `timestamp` carry the visible size (conformance window applied).
                        sink.deliver(STREAM_EVENT_PARAMETER_SETS, &packed, sets.pixel_width, sets.pixel_height);
                    }
                    let flags = if unit.is_sync { STREAM_FLAG_SYNC } else { 0 };
                    sink.deliver(STREAM_EVENT_ACCESS_UNIT, &unit.bytes, flags, unit.rtp_timestamp);
                }
                HevcDepacketizerEvent::Discontinuity(_) => want_keyframe = true,
                HevcDepacketizerEvent::PacketRejected(_) => {}
            }
        }
        if want_keyframe {
            self.send_pli(udp, sink, "discontinuity").await;
        }
    }
}

/// VPS, SPS, PPS, each prefixed by its 4-byte big-endian length.
fn pack_parameter_sets(vps: &[u8], sps: &[u8], pps: &[u8]) -> Vec<u8> {
    let mut packed = Vec::with_capacity(12 + vps.len() + sps.len() + pps.len());
    for nal in [vps, sps, pps] {
        packed.extend_from_slice(&(nal.len() as u32).to_be_bytes());
        packed.extend_from_slice(nal);
    }
    packed
}

async fn receive_loop(udp: UdpSocketHandle, mut state: ReceiveState, sink: StreamSink, shared: Arc<StreamShared>) {
    loop {
        let stalled_at = state.last_datagram + STALL_AFTER;
        let deferred_at = state.pending_pli;
        let report_at = state.next_report;
        tokio::select! {
            () = shared.keyframe.notified() => state.send_pli(&udp, &sink, "requested").await,
            () = tokio::time::sleep_until(deferred_at.unwrap_or(stalled_at)), if deferred_at.is_some() => {
                state.send_pli(&udp, &sink, "coalesced").await;
            }
            () = tokio::time::sleep_until(report_at.unwrap_or(stalled_at)), if report_at.is_some() => {
                state.send_report(&udp, &sink).await;
            }
            () = tokio::time::sleep_until(stalled_at) => {
                // Reported again every `STALL_AFTER` while the silence lasts.
                state.last_datagram = Instant::now();
                sink.text(STREAM_EVENT_STALLED, "no video datagram for 1.5 s");
            }
            received = udp.recv() => match received {
                Ok(datagram) => state.handle_datagram(datagram.source_port, &datagram.data, &udp, &sink).await,
                Err(error) => {
                    sink.text(STREAM_EVENT_ENDED, &format!("tunnel closed: {error}"));
                    return;
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Sound receive path

/// The host's uptime clock in nanoseconds: `mach_absolute_time` converted, not counting sleep. The same clock
/// The daemon stamps audio with (`ScreenAudioHostTime`).
#[cfg(target_vendor = "apple")]
fn host_uptime_nanoseconds() -> u64 {
    // `CLOCK_UPTIME_RAW` in <time.h> (`clockid_t` is a C enum).
    const CLOCK_UPTIME_RAW: u32 = 8;
    unsafe extern "C" {
        fn clock_gettime_nsec_np(clock_id: u32) -> u64;
    }
    unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}

/// The host's uptime clock in nanoseconds: `CLOCK_MONOTONIC`, which does not count sleep. The same clock
/// the recordings use off Apple's systems.
#[cfg(all(target_os = "linux", target_pointer_width = "64"))]
fn host_uptime_nanoseconds() -> u64 {
    const CLOCK_MONOTONIC: i32 = 1;
    #[repr(C)]
    struct TimeSpec {
        seconds: i64,
        nanoseconds: i64,
    }
    unsafe extern "C" {
        fn clock_gettime(clock: i32, time: *mut TimeSpec) -> i32;
    }
    let mut time = TimeSpec { seconds: 0, nanoseconds: 0 };
    // The clock always exists and the pointer is a live local.
    unsafe { clock_gettime(CLOCK_MONOTONIC, &mut time) };
    (time.seconds as u64) * 1_000_000_000 + time.nanoseconds as u64
}

/// The host's uptime clock in nanoseconds: the performance counter, the one the recordings use on Windows.
#[cfg(windows)]
fn host_uptime_nanoseconds() -> u64 {
    unsafe extern "system" {
        fn QueryPerformanceCounter(count: *mut i64) -> i32;
        fn QueryPerformanceFrequency(frequency: *mut i64) -> i32;
    }
    let (mut count, mut frequency) = (0, 0);
    // Neither fails on a supported Windows, and the pointers are live locals.
    unsafe {
        QueryPerformanceCounter(&mut count);
        QueryPerformanceFrequency(&mut frequency);
    }
    (count as u128 * 1_000_000_000 / (frequency as u128).max(1)) as u64
}

/// Nanoseconds of `packets` sound packets.
fn audio_packets_nanoseconds(packets: u64) -> u64 {
    packets.saturating_mul(u64::from(AUDIO_FRAMES_PER_PACKET)).saturating_mul(1_000_000_000) / u64::from(AUDIO_SAMPLE_RATE)
}

/// The sound callback and its context, moved to the sound receive task (same contract as [`StreamSink`]).
#[derive(Clone, Copy)]
pub(crate) struct AudioSink {
    callback: TrailIDeviceAudioCallback,
    context: *mut c_void,
}

// SAFETY: as for `StreamSink`: the context is only handed back to the callback, and the daemon keeps it alive and
// thread-safe until `trail_idevice_audio_close` returns.
unsafe impl Send for AudioSink {}
unsafe impl Sync for AudioSink {}

impl AudioSink {
    fn deliver(&self, kind: i32, data: &[u8], flags: u32, rtp_timestamp: u32, host_nanoseconds: u64) {
        if let Some(callback) = self.callback {
            unsafe { callback(self.context, kind, data.as_ptr(), data.len(), flags, rtp_timestamp, host_nanoseconds) };
        }
    }

    fn text(&self, kind: i32, detail: &str) {
        self.deliver(kind, detail.as_bytes(), 0, 0, 0);
    }
}

/// Places each sound packet on the host clock and keeps the sequence whole.
///
/// The first packet anchors the RTP clock to the host: its first sample is taken as one packet duration before
/// its arrival. Every later unit is `anchor + index × 10 ms`, `index` counted on the RTP clock, so socket jitter
/// never moves a unit; over a recording's length the device and host clocks do not drift enough to matter.
/// Packets that never arrived become silent units at their place (the writer lays units back to back, so a lost
/// packet would otherwise pull the rest of the track earlier); late or repeated packets are dropped.
#[derive(Debug)]
struct AudioTimeline {
    anchor_host_nanoseconds: u64,
    /// RTP timestamp the next packet should carry.
    next_rtp: u32,
    /// Units delivered so far (filled ones included): the next unit's place on the timeline.
    next_index: u64,
}

/// What to do with one RTP packet, from [`AudioTimeline::place`].
#[derive(Debug, PartialEq)]
enum AudioPlacement {
    /// Deliver `fill` silent units first (their RTP timestamps follow from `rtp`), then the packet, at `index`.
    Deliver { fill: u32, index: u64 },
    /// Older than the last one delivered (reordered or repeated): dropped.
    Late,
    /// A gap longer than `AUDIO_MAX_FILL_PACKETS`: not filled; the packet goes right after the last one.
    Restart { missing: u64, index: u64 },
}

impl AudioTimeline {
    fn new(first_rtp: u32, arrival_nanoseconds: u64) -> Self {
        Self {
            anchor_host_nanoseconds: arrival_nanoseconds.saturating_sub(audio_packets_nanoseconds(1)),
            next_rtp: first_rtp,
            next_index: 0,
        }
    }

    fn place(&mut self, rtp: u32) -> AudioPlacement {
        let ahead = rtp.wrapping_sub(self.next_rtp) as i32;
        if ahead < 0 {
            return AudioPlacement::Late;
        }
        let missing = ahead as u32 / AUDIO_FRAMES_PER_PACKET;
        self.next_rtp = rtp.wrapping_add(AUDIO_FRAMES_PER_PACKET);
        if missing > AUDIO_MAX_FILL_PACKETS {
            let index = self.next_index;
            self.next_index = index + 1;
            return AudioPlacement::Restart { missing: u64::from(missing), index };
        }
        let index = self.next_index + u64::from(missing);
        self.next_index = index + 1;
        AudioPlacement::Deliver { fill: missing, index }
    }

    fn host_nanoseconds(&self, index: u64) -> u64 {
        self.anchor_host_nanoseconds.saturating_add(audio_packets_nanoseconds(index))
    }
}

struct AudioReceiveState {
    our_ssrc: u32,
    /// The sound's SSRC, learned from the first RTP packet; packets of another SSRC are ignored.
    media_ssrc: Option<u32>,
    sender_port: u16,
    last_datagram: Instant,
    stats: ReceptionStats,
    last_sender_report: Option<(u32, Instant)>,
    next_report: Option<Instant>,
    timeline: Option<AudioTimeline>,
    late_packets: u64,
}

impl AudioReceiveState {
    fn new(our_ssrc: u32) -> Self {
        Self {
            our_ssrc,
            media_ssrc: None,
            sender_port: AUDIO_SENDER_PORT,
            last_datagram: Instant::now(),
            stats: ReceptionStats::default(),
            last_sender_report: None,
            next_report: None,
            timeline: None,
            late_packets: 0,
        }
    }

    /// Receiver report + SDES: the device's session timeout is an RTCP timeout, for the sound as for the video.
    async fn send_report(&mut self, udp: &UdpSocketHandle, sink: &AudioSink) {
        let now = Instant::now();
        self.next_report = Some(now + REPORT_EVERY);
        let (lsr, dlsr) = self.last_sender_report.map_or((0, 0), |(middle, at)| {
            (middle, delay_since_sender_report(now.saturating_duration_since(at)))
        });
        let block = self.stats.block(self.media_ssrc.unwrap_or(0), lsr, dlsr);
        let packet = build_liveness(self.our_ssrc, &format!("trail-{:08x}", self.our_ssrc), &[block]);
        if let Err(error) = udp.send_to(self.sender_port, packet).await {
            sink.text(AUDIO_EVENT_ISSUE, &format!("sound receiver report not sent: {error}"));
        }
    }

    fn handle_datagram(&mut self, source_port: u16, data: &[u8], sink: &AudioSink) {
        let arrival = host_uptime_nanoseconds();
        self.last_datagram = Instant::now();
        self.sender_port = source_port;
        if is_rtcp(data) {
            if let Some(report) = SenderReport::parse_first(data) {
                self.last_sender_report = Some((report.ntp_middle, Instant::now()));
            }
            return;
        }
        let Some(packet) = RtpPacket::parse(data) else {
            return;
        };
        match self.media_ssrc {
            None => self.media_ssrc = Some(packet.ssrc),
            Some(ssrc) if ssrc != packet.ssrc => return,
            Some(_) => {}
        }
        self.stats.on_packet(packet.sequence_number);
        if self.next_report.is_none() {
            self.next_report = Some(Instant::now());
        }
        let timeline = self.timeline.get_or_insert_with(|| AudioTimeline::new(packet.timestamp, arrival));
        match timeline.place(packet.timestamp) {
            AudioPlacement::Late => {
                self.late_packets += 1;
                if self.late_packets == 1 {
                    sink.text(AUDIO_EVENT_ISSUE, "a late or repeated sound packet was dropped (reported once)");
                }
            }
            AudioPlacement::Restart { missing, index } => {
                sink.text(
                    AUDIO_EVENT_ISSUE,
                    &format!("a gap of {missing} sound packets was not filled; the sound shifts earlier from here"),
                );
                let host = timeline.host_nanoseconds(index);
                sink.deliver(AUDIO_EVENT_UNIT, packet.payload, 0, packet.timestamp, host);
            }
            AudioPlacement::Deliver { fill, index } => {
                let first_filled = index - u64::from(fill);
                for offset in 0..fill {
                    let rtp = packet.timestamp.wrapping_sub((fill - offset) * AUDIO_FRAMES_PER_PACKET);
                    let host = timeline.host_nanoseconds(first_filled + u64::from(offset));
                    sink.deliver(AUDIO_EVENT_UNIT, &AUDIO_SILENCE, AUDIO_FLAG_FILLED, rtp, host);
                }
                let host = timeline.host_nanoseconds(index);
                sink.deliver(AUDIO_EVENT_UNIT, packet.payload, 0, packet.timestamp, host);
            }
        }
    }
}

async fn audio_receive_loop(udp: UdpSocketHandle, mut state: AudioReceiveState, sink: AudioSink) {
    loop {
        let stalled_at = state.last_datagram + AUDIO_STALL_AFTER;
        let report_at = state.next_report;
        tokio::select! {
            () = tokio::time::sleep_until(report_at.unwrap_or(stalled_at)), if report_at.is_some() => {
                state.send_report(&udp, &sink).await;
            }
            () = tokio::time::sleep_until(stalled_at) => {
                // Reported again every `AUDIO_STALL_AFTER` while the silence lasts; the timeline fills the gap
                // when packets come back.
                state.last_datagram = Instant::now();
                sink.text(AUDIO_EVENT_STALLED, "no sound datagram for 1.5 s");
            }
            received = udp.recv() => match received {
                Ok(datagram) => state.handle_datagram(datagram.source_port, &datagram.data, &sink),
                Err(error) => {
                    sink.text(AUDIO_EVENT_ENDED, &format!("tunnel closed: {error}"));
                    return;
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Host (driven by the media actor)

pub(crate) struct OpenedStream {
    id: u64,
    payload_type: Option<u8>,
    ssrc: Option<u32>,
    remote_ssrc: Option<u32>,
}

/// What the device answered when the sound stream opened.
pub(crate) struct OpenedAudio {
    id: u64,
    remote_ssrc: Option<u32>,
}

pub(crate) enum MediaCommand {
    Status(oneshot::Sender<Result<String, Probed>>),
    Open {
        session: uuid::Uuid,
        timeout_seconds: u64,
        sink: StreamSink,
        shared: Arc<StreamShared>,
        reply: oneshot::Sender<Result<OpenedStream, Probed>>,
    },
    Close {
        id: u64,
        reply: oneshot::Sender<Result<(), Probed>>,
    },
    /// Adds the device's sound to the open video stream `stream` (same client session), for a recording.
    OpenAudio {
        stream: u64,
        sink: AudioSink,
        reply: oneshot::Sender<Result<OpenedAudio, Probed>>,
    },
    /// Stops the sound stream `id` alone (by name); the video goes on.
    CloseAudio {
        id: u64,
        reply: oneshot::Sender<Result<(), Probed>>,
    },
    StopSession {
        session: String,
        reply: oneshot::Sender<Result<(), Probed>>,
    },
}

struct ActiveStream {
    id: u64,
    session: String,
    session_id: uuid::Uuid,
    timeout_seconds: u64,
    /// The video stream's name on the phone, when its start answer gave it.
    remote_ssrc: Option<u32>,
    task: JoinHandle<()>,
    /// The sound stream beside the video, while a recording with sound runs.
    audio: Option<ActiveAudio>,
}

struct ActiveAudio {
    id: u64,
    /// The sound stream's name on the phone (it is stopped by it, alone); `None` when nothing named it.
    remote_ssrc: Option<u32>,
    task: JoinHandle<()>,
    sink: AudioSink,
}

/// Ends a sound receive task whose stream goes away with the video (closed, generation closing, tunnel
/// gone) and tells the daemon: its own close was not called, so one last callback is still allowed.
async fn end_audio_with_video(audio: ActiveAudio, reason: &str) {
    end_task(audio.task).await;
    audio.sink.text(AUDIO_EVENT_ENDED, reason);
}

pub(crate) struct MediaHost {
    control: MediaControl,
    active: Option<ActiveStream>,
    next_id: u64,
    probe: TunnelProbe,
}

impl MediaHost {
    pub(crate) fn new(adapter: AdapterHandle, rsd: RsdHandshake, probe: TunnelProbe) -> Self {
        Self { control: MediaControl { adapter, rsd, link: None }, active: None, next_id: 1, probe }
    }

    /// Tells the serve loop a link was dropped and waits (bounded) for whether the tunnel survived; a
    /// failure that left the link usable is not probed (same rule as the tools actor).
    async fn probed(&self, failure: Failure, events: &EventSink) -> Probed {
        if !drops_link(&failure) {
            return failure.into();
        }
        let tunnel = self.probe.check().await;
        events.issue(format!("{} ({}): tunnel {}", failure.1, failure.0, tunnel.as_str()));
        Probed { failure, tunnel: Some(tunnel) }
    }

    pub(crate) async fn handle(&mut self, command: MediaCommand, events: &EventSink) {
        match command {
            MediaCommand::Status(reply) => {
                let result = self.status().await;
                let _ = reply.send(self.probe_result(result, events).await);
            }
            MediaCommand::Open { session, timeout_seconds, sink, shared, reply } => {
                let result = self.open(session, timeout_seconds, sink, shared, events).await;
                let _ = reply.send(self.probe_result(result, events).await);
            }
            MediaCommand::Close { id, reply } => {
                let result = self.close(id).await;
                let _ = reply.send(self.probe_result(result, events).await);
            }
            MediaCommand::OpenAudio { stream, sink, reply } => {
                let result = self.open_audio(stream, sink, events).await;
                let _ = reply.send(self.probe_result(result, events).await);
            }
            MediaCommand::CloseAudio { id, reply } => {
                let result = self.close_audio(id, events).await;
                let _ = reply.send(self.probe_result(result, events).await);
            }
            MediaCommand::StopSession { session, reply } => {
                let result = self.control.stop_bounded(&session).await.map_err(MediaError::failure);
                let _ = reply.send(self.probe_result(result, events).await);
            }
        }
    }

    async fn probe_result<T>(&self, result: Result<T, Failure>, events: &EventSink) -> Result<T, Probed> {
        match result {
            Ok(value) => Ok(value),
            Err(failure) => Err(self.probed(failure, events).await),
        }
    }

    /// The tunnel is gone: ends the receive task (no stop is possible) so nothing fires afterwards.
    async fn abort_active(&mut self) {
        if let Some(active) = self.active.take() {
            end_task(active.task).await;
            if let Some(audio) = active.audio {
                end_audio_with_video(audio, "the tunnel to the device is closed").await;
            }
        }
    }

    /// Answers a command with `failure` because the tunnel is gone. A close still ends the receive task
    /// so no callback fires after the daemon's close returns.
    pub(crate) async fn reject(&mut self, command: MediaCommand, failure: Failure) {
        let failure = Probed::gone(failure);
        match command {
            MediaCommand::Status(reply) => {
                let _ = reply.send(Err(failure));
            }
            MediaCommand::Open { reply, .. } => {
                let _ = reply.send(Err(failure));
            }
            MediaCommand::Close { id, reply } => {
                if let Some(active) = self.active.take_if(|active| active.id == id) {
                    end_task(active.task).await;
                    if let Some(audio) = active.audio {
                        end_audio_with_video(audio, "the tunnel to the device is closed").await;
                    }
                }
                let _ = reply.send(Err(failure));
            }
            MediaCommand::OpenAudio { reply, .. } => {
                let _ = reply.send(Err(failure));
            }
            MediaCommand::CloseAudio { id, reply } => {
                // No callback may fire after the daemon's close returns, even with no stop possible.
                if let Some(audio) = self.active.as_mut().and_then(|active| active.audio.take_if(|audio| audio.id == id)) {
                    end_task(audio.task).await;
                }
                let _ = reply.send(Err(failure));
            }
            MediaCommand::StopSession { reply, .. } => {
                let _ = reply.send(Err(failure));
            }
        }
    }

    /// The generation is closing: end the receive task and stop our own stream (bounded). A stream
    /// whose stop is not confirmed is left to the next open's orphan cleanup.
    pub(crate) async fn shutdown(&mut self, events: &EventSink) {
        if let Some(active) = self.active.take() {
            end_task(active.task).await;
            if let Some(audio) = active.audio {
                end_audio_with_video(audio, "the device session is closing").await;
            }
            // Stops the sound stream too: it belongs to the same client session.
            if let Err(error) = self.control.stop_bounded(&active.session).await {
                events.issue(format!("stream of session {} not confirmed stopped at close: {}", active.session, error.failure().1));
            }
        }
    }

    async fn status(&mut self) -> Result<String, Failure> {
        let answer = match tokio::time::timeout(STATUS_WITHIN, self.control.status()).await {
            Ok(result) => result.map_err(MediaError::failure)?,
            Err(_) => return Err(("timeout", "no media status within 5 s".to_string())),
        };
        Ok(status_json(&parse_status(&answer)))
    }

    async fn open(
        &mut self,
        session: uuid::Uuid,
        timeout_seconds: u64,
        sink: StreamSink,
        shared: Arc<StreamShared>,
        events: &EventSink,
    ) -> Result<OpenedStream, Failure> {
        if self.active.is_some() {
            return Err(("other", "a stream is already open on this generation".to_string()));
        }
        let adapter = &self.control.adapter;
        let udp = adapter
            .bind_udp(0)
            .await
            .map_err(|error| ("unavailable", format!("bind udp: {error}")))?;
        let receiver_ip = adapter.host_ip().to_string();
        let sender_ip = adapter.peer_ip().to_string();
        let our_ssrc = uuid::Uuid::new_v4().as_u128() as u32;
        let offer = build_screen_video_offer(&uuid::Uuid::new_v4().to_string().to_uppercase(), &call_info(), our_ssrc)
            .map_err(|error| ("other", format!("video offer: {error:?}")))?;
        let mut parameters = build_start_video_parameters(
            &receiver_ip,
            udp.local_port(),
            &sender_ip,
            VIDEO_SENDER_PORT,
            offer,
            CLIENT_SUPPORTED_FEATURES,
            MAIN_DISPLAY_ID,
            session,
        );
        // The device keeps an orphaned session this long after a daemon dies.
        parameters.insert("timeout".into(), XPCObject::UInt64(timeout_seconds));

        let started = match tokio::time::timeout(START_WITHIN, self.control.invoke(FEATURE_START, parameters, None)).await
        {
            Ok(Ok(started)) => started,
            Ok(Err(MediaError::Refused(message))) => return Err(("refused", message)),
            Ok(Err(error)) => {
                self.cleanup_after_failed_start(&session, events).await;
                // The tunnel is still up (its loss is the receive path's `ended` and the generation's
                // event): a display-service failure here is "could not start", not "disconnected".
                return Err(match error {
                    MediaError::Transport(message) => ("other", message),
                    other => other.failure(),
                });
            }
            Err(_) => {
                self.cleanup_after_failed_start(&session, events).await;
                return Err(("timeout", "startmediastream timed out".to_string()));
            }
        };
        let negotiated = find_answer(&started, 0).and_then(|answer| parse_screen_video_answer(&answer).ok());
        let state = ReceiveState {
            assembler: negotiated.map(|stream| HevcAccessUnitAssembler::new(stream.payload_type, stream.ssrc)),
            our_ssrc,
            media_ssrc: negotiated.map_or(0, |stream| stream.ssrc),
            sender_port: VIDEO_SENDER_PORT,
            last_datagram: Instant::now(),
            last_pli: None,
            pending_pli: None,
            stats: ReceptionStats::default(),
            last_sender_report: None,
            next_report: None,
            fir_seq: 0,
            emitted_revision: None,
        };
        let id = self.next_id;
        self.next_id += 1;
        let task = tokio::spawn(receive_loop(udp, state, sink, shared));
        let video_ssrc = remote_ssrc(&started);
        self.active = Some(ActiveStream {
            id,
            session: session.to_string(),
            session_id: session,
            timeout_seconds,
            remote_ssrc: video_ssrc,
            task,
            audio: None,
        });
        Ok(OpenedStream {
            id,
            payload_type: negotiated.map(|stream| stream.payload_type),
            ssrc: negotiated.map(|stream| stream.ssrc),
            remote_ssrc: video_ssrc,
        })
    }

    /// A start that may have reached the device (cut off, link failure): its session may be running.
    async fn cleanup_after_failed_start(&mut self, session: &uuid::Uuid, events: &EventSink) {
        if let Err(error) = self.control.stop_bounded(&session.to_string()).await {
            events.issue(format!("session {session} not confirmed stopped after a failed start: {}", error.failure().1));
        }
    }

    async fn close(&mut self, id: u64) -> Result<(), Failure> {
        // Unknown id: closed already (idempotent).
        let Some(active) = self.active.take_if(|active| active.id == id) else {
            return Ok(());
        };
        end_task(active.task).await;
        if let Some(audio) = active.audio {
            end_audio_with_video(audio, "the screen stream closed").await;
        }
        // Stops the sound stream too, if one was left: it belongs to the same client session.
        self.control.stop_bounded(&active.session).await.map_err(MediaError::failure)
    }

    /// Adds the device's sound (`CoreDeviceSystemAudio`, mode 6) to the running video's client session: the
    /// mirror's video is already up when a recording starts; the video is never restarted for it.
    async fn open_audio(&mut self, stream: u64, sink: AudioSink, events: &EventSink) -> Result<OpenedAudio, Failure> {
        let Some(active) = self.active.as_ref().filter(|active| active.id == stream) else {
            return Err(("other", "the screen stream is not open, so no sound can join it".to_string()));
        };
        if active.audio.is_some() {
            return Err(("other", "a sound stream is already open on this screen stream".to_string()));
        }
        let session = active.session_id;
        let session_text = active.session.clone();
        let timeout_seconds = active.timeout_seconds;
        let video_ssrc = active.remote_ssrc;
        let adapter = &self.control.adapter;
        let udp = adapter
            .bind_udp(0)
            .await
            .map_err(|error| ("unavailable", format!("bind udp (sound): {error}")))?;
        let receiver_ip = adapter.host_ip().to_string();
        let sender_ip = adapter.peer_ip().to_string();
        let offer = build_screen_audio_offer(&uuid::Uuid::new_v4().to_string().to_uppercase(), &call_info())
            .map_err(|error| ("other", format!("sound offer: {error:?}")))?;
        let mut parameters = build_start_audio_parameters(
            &receiver_ip,
            udp.local_port(),
            &sender_ip,
            AUDIO_SENDER_PORT,
            offer,
            CLIENT_SUPPORTED_FEATURES,
            session,
        );
        // Same device-side timeout as the video: an orphan of a killed daemon dies with it.
        parameters.insert("timeout".into(), XPCObject::UInt64(timeout_seconds));

        let started = match tokio::time::timeout(START_WITHIN, self.control.invoke(FEATURE_START, parameters, None)).await
        {
            Ok(Ok(started)) => started,
            // The device refused: nothing was started (a phone that wants the sound
            // before the video answers here).
            Ok(Err(MediaError::Refused(message))) => return Err(("refused", message)),
            Ok(Err(error)) => {
                self.cleanup_audio_after_failed_start(&session_text, video_ssrc, events).await;
                return Err(match error {
                    MediaError::Transport(message) => ("other", message),
                    other => other.failure(),
                });
            }
            Err(_) => {
                self.cleanup_audio_after_failed_start(&session_text, video_ssrc, events).await;
                return Err(("timeout", "startmediastream (sound) timed out".to_string()));
            }
        };
        let audio_ssrc = match remote_ssrc(&started) {
            Some(ssrc) => Some(ssrc),
            None => self.audio_ssrc_from_status(&session_text, video_ssrc, events).await,
        };
        if audio_ssrc.is_none() {
            events.issue(format!(
                "the sound stream of session {session_text} has no name on the phone; it will stop with the screen stream"
            ));
        }
        let id = self.next_id;
        self.next_id += 1;
        let our_ssrc = uuid::Uuid::new_v4().as_u128() as u32;
        let task = tokio::spawn(audio_receive_loop(udp, AudioReceiveState::new(our_ssrc), sink));
        // Commands run one at a time on this actor, so the video checked above is still the active one.
        if let Some(active) = self.active.as_mut() {
            active.audio = Some(ActiveAudio { id, remote_ssrc: audio_ssrc, task, sink });
        }
        Ok(OpenedAudio { id, remote_ssrc: audio_ssrc })
    }

    /// The sound stream of `session` when the start answer did not name it: the session's one stream that is
    /// not the video. `None` when the status cannot tell (unreadable, or no single candidate).
    async fn audio_ssrc_from_status(&mut self, session: &str, video_ssrc: Option<u32>, events: &EventSink) -> Option<u32> {
        let status = match tokio::time::timeout(STATUS_WITHIN, self.control.status()).await {
            Ok(Ok(status)) => status,
            Ok(Err(error)) => {
                events.issue(format!("media status unreadable while naming the sound stream: {}", error.failure().1));
                return None;
            }
            Err(_) => {
                events.issue("no media status within 5 s while naming the sound stream".to_string());
                return None;
            }
        };
        let candidates: Vec<u32> =
            streams_of(&status, session).into_iter().flatten().filter(|ssrc| Some(*ssrc) != video_ssrc).collect();
        match (video_ssrc, candidates.as_slice()) {
            (Some(_), [only]) => Some(*only),
            _ => None,
        }
    }

    /// A sound start that may have reached the device: stop that stream alone if it can be named; never the
    /// whole session, which would end the video.
    async fn cleanup_audio_after_failed_start(&mut self, session: &str, video_ssrc: Option<u32>, events: &EventSink) {
        let Some(ssrc) = self.audio_ssrc_from_status(session, video_ssrc, events).await else {
            events.issue(format!(
                "a failed sound start of session {session} could not be named; if it runs, it stops with the screen stream"
            ));
            return;
        };
        if let Err(error) = self.control.stop_streams_bounded(session, &[ssrc]).await {
            events.issue(format!(
                "sound stream of session {session} not confirmed stopped after a failed start: {}",
                error.failure().1
            ));
        }
    }

    async fn close_audio(&mut self, id: u64, events: &EventSink) -> Result<(), Failure> {
        // Unknown id: closed already, or gone with the video (idempotent).
        let Some(active) = self.active.as_mut() else {
            return Ok(());
        };
        let Some(audio) = active.audio.take_if(|audio| audio.id == id) else {
            return Ok(());
        };
        let session = active.session.clone();
        let video_ssrc = active.remote_ssrc;
        end_task(audio.task).await;
        let ssrc = match audio.remote_ssrc {
            Some(ssrc) => Some(ssrc),
            None => self.audio_ssrc_from_status(&session, video_ssrc, events).await,
        };
        let Some(ssrc) = ssrc else {
            return Err((
                "kept",
                format!("the sound stream of session {session} has no name on the phone, so it was not stopped; it stops with the screen stream"),
            ));
        };
        self.control.stop_streams_bounded(&session, &[ssrc]).await.map_err(MediaError::failure)
    }
}

/// What the generation's serve loop sends the media actor.
pub(crate) enum MediaMsg {
    Command(MediaCommand),
    /// The tunnel is gone: answer every command `unavailable` from now on.
    TunnelLost,
}

/// The media actor: handles media commands one at a time, as its own future polled beside the serve loop's
/// other work (lock monitor, tunnel check, pings), so a slow request never starves them. Ends when its
/// channel closes (the generation is closing): our own stream is stopped first (bounded), unless the
/// tunnel is gone.
pub(crate) async fn run_media(mut host: MediaHost, mut messages: mpsc::UnboundedReceiver<MediaMsg>, events: EventSink) {
    let mut lost: Option<Failure> = None;
    while let Some(message) = messages.recv().await {
        match message {
            MediaMsg::TunnelLost => lost = Some(("unavailable", "the tunnel to the device is closed".to_string())),
            MediaMsg::Command(command) => match &lost {
                Some(failure) => host.reject(command, failure.clone()).await,
                None => host.handle(command, &events).await,
            },
        }
    }
    if lost.is_some() {
        host.abort_active().await;
    } else {
        host.shutdown(&events).await;
    }
}

/// Aborts the receive task and waits until its future is dropped: no callback can fire after this.
async fn end_task(task: JoinHandle<()>) {
    task.abort();
    let _ = task.await;
}

fn find_answer(value: &plist::Value, depth: usize) -> Option<Vec<u8>> {
    if depth > 4 {
        return None;
    }
    match value {
        plist::Value::Dictionary(dictionary) => {
            if let Some(plist::Value::Data(answer)) = dictionary.get("negotiatorAnswer") {
                return Some(answer.clone());
            }
            dictionary.values().find_map(|nested| find_answer(nested, depth + 1))
        }
        plist::Value::Array(items) => items.iter().find_map(|nested| find_answer(nested, depth + 1)),
        _ => None,
    }
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opaque handle the daemon holds for the open stream of one generation.
pub struct TrailIDeviceStream {
    id: u64,
    shared: Arc<StreamShared>,
    requests: mpsc::WeakUnboundedSender<Request>,
}

fn write_json(out: *mut *mut c_char, json: String) {
    if !out.is_null() {
        unsafe { *out = crate::c_string_into_raw(json) };
    }
}

/// The `error` object of a media reply: `kind`, `message` and, when the actor proved it, `tunnel`.
fn failure_fields(failure: &Probed) -> String {
    probed_error_value(failure).to_string()
}

/// Waits for the generation thread's answer. A thread that ended is a tunnel that is gone.
fn await_answer<T>(answer: oneshot::Receiver<Result<T, Probed>>) -> Result<T, Probed> {
    answer
        .blocking_recv()
        .map_err(|_| Probed::gone(("unavailable", "the generation thread ended".to_string())))?
}

/// Submits a media command; a closed generation or ended thread is a tunnel that is gone.
fn submit_media(generation: &TrailIDeviceGeneration, command: MediaCommand) -> Result<(), Probed> {
    submit(generation, Request::Media(command)).map_err(Probed::gone)
}

fn simple_json(result: &Result<(), Probed>) -> String {
    match result {
        Ok(()) => r#"{"ok":true,"error":null}"#.to_string(),
        Err(failure) => format!(r#"{{"ok":false,"error":{}}}"#, failure_fields(failure)),
    }
}

/// Reads the media server status, read only: no session is started or stopped. Blocks (bounded to
/// 5 s). Writes a malloc'd JSON answer to `out_json` (free it with `trail_idevice_string_free`):
/// `{"ok":true,"status":{"running":bool,"listed":bool,"streams":[{"clientSessionId":"<lowercase uuid>"|null,
/// "remoteSsrc":n|null,"payloadType":n|null}]},"error":null}` or
/// `{"ok":false,"status":null,"error":{"kind":"unavailable|refused|timeout","message":"...","tunnel":"alive|lost"}}`
/// (`tunnel` is present when the actor proved the tunnel after dropping a link, or found it gone). `listed`
/// is false when the answer had a shape not seen (then `streams` is empty and says nothing).
/// `out_json` is left null for a null handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_media_status_json(
    generation: *const TrailIDeviceGeneration,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let (reply, answer) = oneshot::channel();
    let result = submit_media(generation, MediaCommand::Status(reply)).and_then(|()| await_answer(answer));
    write_json(
        out_json,
        match result {
            Ok(status) => format!(r#"{{"ok":true,"status":{status},"error":null}}"#),
            Err(failure) => format!(r#"{{"ok":false,"status":null,"error":{}}}"#, failure_fields(&failure)),
        },
    );
}

/// Starts the VIDEO-ONLY screen stream of display 1 for the client session `client_session_id` (a UUID
/// string) and begins delivering it to `callback`. `timeout_seconds` is the device-side session
/// timeout: an orphaned session (daemon killed) dies after it. Blocks (bounded to ~15 s).
/// Writes a malloc'd JSON answer to `out_json`:
/// `{"ok":true,"info":{"payloadType":n|null,"ssrc":n|null,"remoteSsrc":n|null},"error":null}` or
/// `{"ok":false,"info":null,"error":{"kind":"unavailable|refused|other","message":"..."}}`.
/// Returns the stream handle, or null on failure (or invalid arguments, with `out_json` left null).
///
/// Callback `kind`: 1 parameter sets (VPS, SPS, PPS, each prefixed by a 4-byte big-endian length; sent
/// before the first access unit and whenever they change; `flags` = visible width and `timestamp` =
/// visible height in pixels, the SPS conformance window applied), 2 access unit (AVCC length-prefixed NAL
/// units; `flags` bit 0 = sync sample; `timestamp` = RTP timestamp), 3 stalled (no datagram for 1.5 s;
/// `data` = UTF-8 detail), 4 ended (tunnel closed or receive failed; UTF-8 detail), 5 issue (a best
/// effort step failed; UTF-8 detail, no action). `data` is valid only during the call. The callback runs
/// on the generation thread, must not block, and is never called after `trail_idevice_stream_close`
/// returns nor after a failed open returns. `context` must stay valid until then.
///
/// # Safety
/// `generation` must be a live handle; `client_session_id` a valid NUL-terminated C string;
/// `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_stream_open(
    generation: *const TrailIDeviceGeneration,
    client_session_id: *const c_char,
    timeout_seconds: u64,
    callback: TrailIDeviceStreamCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceStream {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    if client_session_id.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(session) = unsafe { CStr::from_ptr(client_session_id) }.to_str() else {
        return std::ptr::null_mut();
    };
    let fail = |failure: Probed| {
        write_json(out_json, format!(r#"{{"ok":false,"info":null,"error":{}}}"#, failure_fields(&failure)));
        std::ptr::null_mut()
    };
    let Ok(session) = uuid::Uuid::parse_str(session) else {
        return fail(Probed::from(("other", "the client session id is not a UUID".to_string())));
    };
    let shared = Arc::new(StreamShared { keyframe: Notify::new() });
    let (reply, answer) = oneshot::channel();
    let command = MediaCommand::Open {
        session,
        timeout_seconds,
        sink: StreamSink { callback, context },
        shared: shared.clone(),
        reply,
    };
    let Some(requests) = generation.weak_requests() else {
        return fail(Probed::gone(("unavailable", "the generation is closed".to_string())));
    };
    if let Err(failure) = submit_media(generation, command) {
        return fail(failure);
    }
    match await_answer(answer) {
        Ok(opened) => {
            write_json(
                out_json,
                format!(
                    r#"{{"ok":true,"info":{{"payloadType":{},"ssrc":{},"remoteSsrc":{}}},"error":null}}"#,
                    optional(opened.payload_type),
                    optional(opened.ssrc),
                    optional(opened.remote_ssrc),
                ),
            );
            Box::into_raw(Box::new(TrailIDeviceStream { id: opened.id, shared, requests }))
        }
        Err(failure) => fail(failure),
    }
}

/// Asks the device for a keyframe (an RTCP PLI). A request less than 200 ms after a previous one is
/// dropped. Null is a no-op.
///
/// # Safety
/// `stream` must be null or a live handle from `trail_idevice_generation_stream_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_stream_request_keyframe(stream: *const TrailIDeviceStream) {
    if let Some(stream) = unsafe { stream.as_ref() } {
        stream.shared.keyframe.notify_one();
    }
}

/// Stops the receive task, then stops ONLY this client session's streams on the device (by name; `stopAll`
/// only when nothing else runs), bounded to 5 s, and frees the handle. Writes a malloc'd JSON answer to
/// `out_json`: `{"ok":true,"error":null}` or
/// `{"ok":false,"error":{"kind":"kept|timeout|unavailable|refused","message":"..."}}`. `kept`: other
/// sessions' streams prevent `stopAll`; the stop is not confirmed in any error case. No callback fires
/// after it returns. The handle is invalid afterwards (do not close twice). Null is a no-op.
///
/// # Safety
/// `stream` must be null or a handle from `trail_idevice_generation_stream_open` not closed yet;
/// `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_stream_close(stream: *mut TrailIDeviceStream, out_json: *mut *mut c_char) {
    if !out_json.is_null() {
        unsafe { *out_json = std::ptr::null_mut() };
    }
    if stream.is_null() {
        return;
    }
    let stream = unsafe { Box::from_raw(stream) };
    let result = match stream.requests.upgrade() {
        Some(requests) => {
            let (reply, answer) = oneshot::channel();
            match requests.send(Request::Media(MediaCommand::Close { id: stream.id, reply })) {
                Ok(()) => await_answer(answer),
                Err(_) => Err(Probed::gone(("unavailable", "the generation thread ended".to_string()))),
            }
        }
        None => Err(Probed::gone(("unavailable", "the generation is closed".to_string()))),
    };
    write_json(out_json, simple_json(&result));
}

/// Opaque handle the daemon holds for the sound stream beside an open screen stream.
pub struct TrailIDeviceAudio {
    id: u64,
    requests: mpsc::WeakUnboundedSender<Request>,
}

/// Adds the device's sound to the open screen stream `stream` (same client session, `CoreDeviceSystemAudio`,
/// mode 6) and begins delivering it to `callback`, for a recording with sound: the video is not restarted.
/// The sound session holds the iPhone microphone while open, so it lives only while that recording runs.
/// Blocks (bounded to ~15 s). Writes a malloc'd JSON answer to `out_json`:
/// `{"ok":true,"info":{"remoteSsrc":n|null,"sampleRate":48000,"channels":2,"framesPerPacket":480,
/// "audioSpecificConfig":"f8e65000"},"error":null}` or
/// `{"ok":false,"info":null,"error":{"kind":"unavailable|refused|timeout|other","message":"..."}}` (`refused`:
/// the device answered with an error and nothing was started). Returns the handle, or null on failure (or
/// invalid arguments, with `out_json` left null).
///
/// Callback `kind`: 1 unit (one raw AAC-ELD access unit; `flags` bit 0 = silence put in place of packets that
/// never arrived; `rtp_timestamp`; `host_nanoseconds` = host uptime, `CLOCK_UPTIME_RAW`, of the unit's first
/// sample, the RTP clock anchored to the host at the first packet), 2 stalled (no datagram for 1.5 s; UTF-8
/// detail), 3 ended (the tunnel closed, or the screen stream closed or the generation is closing: no more
/// units; UTF-8 detail), 4 issue (a best effort step failed; UTF-8 detail). `data` is valid only during the
/// call. The callback runs on the generation thread, must not block, and is never called after
/// `trail_idevice_audio_close` returns nor after a failed open returns. `context` must stay valid until then.
///
/// # Safety
/// `stream` must be a live handle from `trail_idevice_generation_stream_open` (not closed while this call
/// runs); `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_stream_audio_open(
    stream: *const TrailIDeviceStream,
    callback: TrailIDeviceAudioCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceAudio {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(stream) = (unsafe { stream.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let fail = |failure: Probed| {
        write_json(out_json, format!(r#"{{"ok":false,"info":null,"error":{}}}"#, failure_fields(&failure)));
        std::ptr::null_mut()
    };
    let Some(requests) = stream.requests.upgrade() else {
        return fail(Probed::gone(("unavailable", "the generation is closed".to_string())));
    };
    let (reply, answer) = oneshot::channel();
    let command = MediaCommand::OpenAudio { stream: stream.id, sink: AudioSink { callback, context }, reply };
    if requests.send(Request::Media(command)).is_err() {
        return fail(Probed::gone(("unavailable", "the generation thread ended".to_string())));
    }
    // Not kept alive by the handle: the generation's own sender decides when it closes.
    drop(requests);
    match await_answer(answer) {
        Ok(opened) => {
            write_json(
                out_json,
                format!(
                    r#"{{"ok":true,"info":{{"remoteSsrc":{},"sampleRate":{AUDIO_SAMPLE_RATE},"channels":{AUDIO_CHANNELS},"framesPerPacket":{AUDIO_FRAMES_PER_PACKET},"audioSpecificConfig":"{AUDIO_SPECIFIC_CONFIG_HEX}"}},"error":null}}"#,
                    optional(opened.remote_ssrc),
                ),
            );
            Box::into_raw(Box::new(TrailIDeviceAudio { id: opened.id, requests: stream.requests.clone() }))
        }
        Err(failure) => fail(failure),
    }
}

/// Ends the sound receive task, then stops ONLY the sound stream on the device (by name, never `stopAll`; the
/// video goes on), bounded to 5 s, and frees the handle. Idempotent on the device side: a sound stream that
/// already went with its screen stream answers ok. Writes a malloc'd JSON answer to `out_json`:
/// `{"ok":true,"error":null}` or `{"ok":false,"error":{"kind":"kept|timeout|unavailable|refused","message":"..."}}`
/// (`kept`: the phone did not name or did not drop the sound stream; it ends with the screen stream). No
/// callback fires after it returns. The handle is invalid afterwards (do not close twice). Null is a no-op.
///
/// # Safety
/// `audio` must be null or a handle from `trail_idevice_stream_audio_open` not closed yet; `out_json` null or
/// valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_audio_close(audio: *mut TrailIDeviceAudio, out_json: *mut *mut c_char) {
    if !out_json.is_null() {
        unsafe { *out_json = std::ptr::null_mut() };
    }
    if audio.is_null() {
        return;
    }
    let audio = unsafe { Box::from_raw(audio) };
    let result = match audio.requests.upgrade() {
        Some(requests) => {
            let (reply, answer) = oneshot::channel();
            match requests.send(Request::Media(MediaCommand::CloseAudio { id: audio.id, reply })) {
                Ok(()) => await_answer(answer),
                Err(_) => Err(Probed::gone(("unavailable", "the generation thread ended".to_string()))),
            }
        }
        None => Err(Probed::gone(("unavailable", "the generation is closed".to_string()))),
    };
    write_json(out_json, simple_json(&result));
}

/// Stops the streams of an arbitrary client session id (orphans of our own previous daemon) with the same
/// algorithm as `trail_idevice_stream_close`; never stops a session that is not named. Blocks (bounded
/// to ~5 s). Writes a malloc'd JSON answer to `out_json`, shaped like `trail_idevice_stream_close`'s.
/// `out_json` is left null for a null handle or id.
///
/// # Safety
/// `generation` must be null or a live handle; `client_session_id` null or a valid C string; `out_json`
/// null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_media_stop_session_json(
    generation: *const TrailIDeviceGeneration,
    client_session_id: *const c_char,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    if client_session_id.is_null() {
        return;
    }
    let Ok(session) = unsafe { CStr::from_ptr(client_session_id) }.to_str() else {
        return;
    };
    let (reply, answer) = oneshot::channel();
    let command = MediaCommand::StopSession { session: session.to_string(), reply };
    let result = submit_media(generation, command).and_then(|()| await_answer(answer));
    write_json(out_json, simple_json(&result));
}

/// Captures a PNG of the primary display through the screen-capture service (no media session, so the
/// iPhone microphone stays free), on the generation's capture actor (service client kept open, `capture.rs`). Blocks (bounded to 15 s; 1-5 s seen over Wi-Fi). On success writes the PNG
/// to `*out_data` / `*out_len` (free with `trail_idevice_bytes_free`) and `{"ok":true,"error":null}` to
/// `*out_json`; on failure `*out_data` is null and `*out_json` is `{"ok":false,"error":{"kind":
/// "unavailable|timeout|other","message":"..."}}`. All outputs are left null/0 for invalid arguments.
///
/// # Safety
/// `generation` must be null or a live handle; the three out pointers null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_screenshot(
    generation: *const TrailIDeviceGeneration,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    out_json: *mut *mut c_char,
) {
    if out_data.is_null() || out_len.is_null() || out_json.is_null() {
        return;
    }
    unsafe {
        *out_data = std::ptr::null_mut();
        *out_len = 0;
        *out_json = std::ptr::null_mut();
    }
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let (reply, answer) = oneshot::channel();
    let result = submit(generation, Request::Capture(crate::capture::CaptureCommand { reply }))
        .map_err(Probed::gone)
        .and_then(|()| await_answer(answer));
    match result {
        Ok(png) => {
            let boxed = png.into_boxed_slice();
            let len = boxed.len();
            unsafe {
                *out_len = len;
                *out_data = Box::into_raw(boxed).cast::<u8>();
            }
            write_json(out_json, simple_json(&Ok(())));
        }
        Err(failure) => write_json(out_json, simple_json(&Err(failure))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_errors_carry_the_tunnel_verdict_only_when_probed() {
        let plain = Probed::from(("refused", "no".to_string()));
        assert_eq!(simple_json(&Err(plain)), r#"{"ok":false,"error":{"kind":"refused","message":"no"}}"#);
        let lost = Probed::gone(("unavailable", "the tunnel to the device is closed".to_string()));
        assert_eq!(
            simple_json(&Err(lost)),
            r#"{"ok":false,"error":{"kind":"unavailable","message":"the tunnel to the device is closed","tunnel":"lost"}}"#
        );
        let alive = Probed { failure: ("timeout", "slow".to_string()), tunnel: Some(crate::generation::Tunnel::Alive) };
        assert!(failure_fields(&alive).contains(r#""tunnel":"alive""#));
    }

    fn dict(pairs: Vec<(&str, plist::Value)>) -> plist::Value {
        plist::Value::Dictionary(pairs.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
    }

    /// A stream as the media server lists it (seen on iOS 27.2), started by the client session `id`.
    fn stream(id: &str, ssrc: u64) -> plist::Value {
        let uuid = dict(vec![("uuid", plist::Value::String(id.into()))]);
        let options = dict(vec![("avcMediaStreamOptionClientSessionID", uuid)]);
        let config = dict(vec![("RemoteSSRC", plist::Value::Integer(ssrc.into())), ("LocalSSRC", plist::Value::Integer(7.into()))]);
        dict(vec![("connection", dict(vec![("options", options), ("streamConfig", config)]))])
    }

    fn status(sessions: Vec<plist::Value>) -> plist::Value {
        dict(vec![("sessions", plist::Value::Array(sessions))])
    }

    #[test]
    fn only_the_streams_of_one_client_session_are_named_for_stopping() {
        let ours = "f608fea1-4ad9-4b5e-be7b-de38a2fbb0df";
        let theirs = stream("0b7e9d3c-1111-4c2a-9e43-5d1f0a6b7c88", 11);
        assert!(streams_of(&status(vec![theirs.clone()]), ours).is_empty(), "another client's screen sharing is left running");
        let all = status(vec![stream(ours, 2_292_078_377), theirs, stream(&ours.to_uppercase(), 5)]);
        assert_eq!(streams_of(&all, ours), vec![Some(2_292_078_377), Some(5)]);
        assert!(streams_of(&status(vec![]), ours).is_empty());
        assert!(streams_of(&plist::Value::Boolean(false), ours).is_empty(), "an answer of another shape stops nothing");
    }

    #[test]
    fn a_stream_is_named_by_its_remote_ssrc() {
        assert_eq!(remote_ssrc(&stream("a", 2_292_078_377)), Some(2_292_078_377));
        assert_eq!(remote_ssrc(&dict(vec![("connection", dict(vec![]))])), None);
        assert_eq!(remote_ssrc(&stream("a", u64::from(u32::MAX) + 1)), None, "not a UInt32, not a name the phone takes");
    }

    #[test]
    fn all_streams_are_stopped_only_when_nothing_but_the_sessions_own_runs() {
        let ours = "f608fea1-4ad9-4b5e-be7b-de38a2fbb0df";
        let recorder = stream("0b7e9d3c-1111-4c2a-9e43-5d1f0a6b7c88", 11);
        let mut nameless = stream(ours, 0);
        nameless.as_dictionary_mut().unwrap().insert(
            "connection".into(),
            dict(vec![(
                "options",
                dict(vec![("avcMediaStreamOptionClientSessionID", dict(vec![("uuid", plist::Value::String(ours.into()))]))]),
            )]),
        );

        assert_eq!(next_stop(&status(vec![recorder.clone()]), ours, Asked::Nothing), Stop::Done, "nothing of ours runs");
        assert_eq!(next_stop(&status(vec![stream(ours, 5), recorder.clone()]), ours, Asked::Nothing), Stop::Named(vec![5]));
        // Asked by name and still listed: the phone may not have caught up.
        assert_eq!(next_stop(&status(vec![stream(ours, 5)]), ours, Asked::ByName), Stop::All);
        assert_eq!(
            next_stop(&status(vec![stream(ours, 5), recorder.clone()]), ours, Asked::ByName),
            Stop::Kept { others: 1 },
            "never stopAll while the recorder's video runs"
        );
        assert_eq!(next_stop(&status(vec![nameless.clone()]), ours, Asked::Nothing), Stop::All, "a stream without a name");
        assert_eq!(
            next_stop(&status(vec![nameless.clone()]), ours, Asked::All),
            Stop::Kept { others: 0 },
            "still listed after stopAll: an error, not a second stopAll"
        );
        assert_eq!(next_stop(&status(vec![]), ours, Asked::All), Stop::Done, "confirmed by the phone's list");
        let unlisted = dict(vec![]);
        // Diverges from iphone-cli (which sends stopAll here): never blind, it could end another client's stream.
        assert_eq!(next_stop(&unlisted, ours, Asked::Nothing), Stop::Unlisted, "a status without the list");
        assert_eq!(next_stop(&unlisted, ours, Asked::All), Stop::Unlisted, "never a blind stopAll, even after one");
        assert_eq!(next_stop(&plist::Value::Boolean(false), ours, Asked::ByName), Stop::Unlisted);
        assert_eq!(next_stop(&status(vec![nameless, recorder]), ours, Asked::Nothing), Stop::Kept { others: 1 });
    }

    #[test]
    fn the_status_is_parsed_defensively_and_rendered_as_json() {
        let ours = "F608FEA1-4AD9-4B5E-BE7B-DE38A2FBB0DF";
        let parsed = parse_status(&status(vec![stream(ours, 5), dict(vec![])]));
        assert!(parsed.running && parsed.listed);
        assert_eq!(parsed.streams.len(), 2);
        assert_eq!(parsed.streams[0].client_session_id.as_deref(), Some("f608fea1-4ad9-4b5e-be7b-de38a2fbb0df"));
        assert_eq!(parsed.streams[0].remote_ssrc, Some(5));
        assert_eq!(parsed.streams[1].client_session_id, None, "a stream without an owner is not ours");
        assert_eq!(
            status_json(&parsed),
            r#"{"running":true,"listed":true,"streams":[{"clientSessionId":"f608fea1-4ad9-4b5e-be7b-de38a2fbb0df","remoteSsrc":5,"payloadType":null},{"clientSessionId":null,"remoteSsrc":null,"payloadType":null}]}"#
        );

        let idle = parse_status(&status(vec![]));
        assert!(!idle.running && idle.listed && idle.streams.is_empty());

        let unknown = parse_status(&dict(vec![("running", plist::Value::Boolean(true))]));
        assert!(unknown.running && !unknown.listed && unknown.streams.is_empty(), "a shape not seen: only what is known");
        assert_eq!(status_json(&unknown), r#"{"running":true,"listed":false,"streams":[]}"#);
        assert!(!parse_status(&plist::Value::Boolean(false)).running);
    }

    #[test]
    fn a_keyframe_request_inside_the_window_is_deferred_not_dropped() {
        let now = Instant::now();
        assert_eq!(pli_decision(None, now), PliDecision::SendNow);
        assert_eq!(pli_decision(Some(now), now + Duration::from_millis(50)), PliDecision::DeferUntil(now + KEYFRAME_COALESCE));
        assert_eq!(pli_decision(Some(now), now + KEYFRAME_COALESCE), PliDecision::SendNow);
        assert_eq!(pli_decision(Some(now), now + Duration::from_secs(2)), PliDecision::SendNow);
    }

    #[test]
    fn the_report_block_counts_the_extended_sequence_and_the_loss() {
        let mut stats = ReceptionStats::default();
        for seq in [65530u16, 65531, 65532, 65534, 65535, 0, 1, 1] {
            stats.on_packet(seq);
        }
        // 65530..=65535 then 0, 1 of the next cycle: highest 65537, 8 expected; 65533 missing, one duplicate.
        assert_eq!(stats.extended_highest(), 0x1_0001);
        assert_eq!(stats.expected(), 8);
        let block = stats.block(7, 0xAABB_CCDD, 65536);
        assert_eq!(block.source_ssrc, 7);
        assert_eq!(block.highest_seq, 0x1_0001);
        assert_eq!(block.cumulative_lost, 0, "the duplicate hides the one missing packet, as RFC 3550 allows");
        assert_eq!((block.lsr, block.dlsr, block.jitter), (0xAABB_CCDD, 65536, 0));

        // The next interval: 4 expected (2..=5), 2 received (3, 5): half lost.
        for seq in [3u16, 5] {
            stats.on_packet(seq);
        }
        let block = stats.block(7, 0, 0);
        assert_eq!(block.highest_seq, 0x1_0005);
        assert_eq!(block.fraction_lost, 128);
        assert_eq!(block.cumulative_lost, 2);
        // Reordered older packets do not move the highest sequence.
        stats.on_packet(4);
        assert_eq!(stats.extended_highest(), 0x1_0005);
    }

    #[test]
    fn the_delay_since_the_sender_report_is_in_65536ths_of_a_second() {
        assert_eq!(delay_since_sender_report(Duration::from_secs(1)), 65536);
        assert_eq!(delay_since_sender_report(Duration::from_millis(500)), 32768);
        assert_eq!(delay_since_sender_report(Duration::ZERO), 0);
    }

    #[test]
    fn parameter_sets_are_packed_with_big_endian_length_prefixes() {
        assert_eq!(
            pack_parameter_sets(&[0x40, 1], &[0x42, 1, 2], &[0x44]),
            vec![0, 0, 0, 2, 0x40, 1, 0, 0, 0, 3, 0x42, 1, 2, 0, 0, 0, 1, 0x44]
        );
    }

    #[test]
    fn the_start_answer_is_found_at_any_depth() {
        let nested = dict(vec![("a", plist::Value::Array(vec![dict(vec![("negotiatorAnswer", plist::Value::Data(vec![1, 2]))])]))]);
        assert_eq!(find_answer(&nested, 0), Some(vec![1, 2]));
        assert_eq!(find_answer(&dict(vec![]), 0), None);
    }

    #[test]
    fn sound_units_sit_on_the_host_clock_from_the_first_packet() {
        let mut timeline = AudioTimeline::new(1_000, 50_000_000);
        // The first sample is one packet (10 ms) before the first arrival.
        assert_eq!(timeline.place(1_000), AudioPlacement::Deliver { fill: 0, index: 0 });
        assert_eq!(timeline.host_nanoseconds(0), 40_000_000);
        assert_eq!(timeline.place(1_480), AudioPlacement::Deliver { fill: 0, index: 1 });
        assert_eq!(timeline.host_nanoseconds(1), 50_000_000);
    }

    #[test]
    fn lost_sound_packets_become_silence_and_late_ones_are_dropped() {
        let mut timeline = AudioTimeline::new(u32::MAX - 479, 0);
        assert_eq!(timeline.place(u32::MAX - 479), AudioPlacement::Deliver { fill: 0, index: 0 });
        // Two packets lost across the RTP wrap.
        assert_eq!(timeline.place(960), AudioPlacement::Deliver { fill: 2, index: 3 });
        assert_eq!(timeline.place(480), AudioPlacement::Late);
        assert_eq!(timeline.place(1_440), AudioPlacement::Deliver { fill: 0, index: 4 });
        let far = 1_440u32 + 480 * (AUDIO_MAX_FILL_PACKETS + 2);
        assert_eq!(timeline.place(far), AudioPlacement::Restart { missing: u64::from(AUDIO_MAX_FILL_PACKETS + 1), index: 5 });
        assert_eq!(timeline.place(far + 480), AudioPlacement::Deliver { fill: 0, index: 6 });
    }
}
