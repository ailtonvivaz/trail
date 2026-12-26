//! Wire format of the library's media replies and callbacks.

use bytes::Bytes;
use serde::Deserialize;

use crate::{
    IosDeviceAudioEvent, IosDeviceAudioFormat, IosDeviceDisplayInfo, IosDeviceGenerationFailure,
    IosDeviceGenerationJson, IosDeviceMediaFailure, IosDeviceMediaStatus, IosDeviceMediaStream, IosDevicePixelSize,
    IosDeviceStreamEvent, IosDeviceStreamInfo,
};

#[derive(Deserialize)]
struct MediaErrorBody {
    kind: String,
    message: String,
    /// `"alive"` | `"lost"` when the library proved the tunnel after dropping a link; `lost` beats
    /// the kind.
    tunnel: Option<String>,
}

#[derive(Deserialize)]
struct MediaStatusReply {
    ok: bool,
    status: Option<Status>,
    error: Option<MediaErrorBody>,
}

#[derive(Deserialize)]
struct Status {
    running: bool,
    listed: Option<bool>,
    streams: Vec<Stream>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Stream {
    client_session_id: Option<String>,
    remote_ssrc: Option<u32>,
    payload_type: Option<i64>,
}

#[derive(Deserialize)]
struct StreamOpenReply {
    ok: bool,
    info: Option<StreamInfo>,
    error: Option<MediaErrorBody>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StreamInfo {
    payload_type: Option<i64>,
    ssrc: Option<u32>,
    remote_ssrc: Option<u32>,
}

#[derive(Deserialize)]
struct AudioOpenReply {
    ok: bool,
    info: Option<AudioInfo>,
    error: Option<MediaErrorBody>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AudioInfo {
    remote_ssrc: Option<u32>,
    sample_rate: i64,
    channels: i64,
    frames_per_packet: i64,
    audio_specific_config: String,
}

#[derive(Deserialize)]
struct DisplayReply {
    ok: bool,
    values: Option<DisplayValues>,
    error: Option<MediaErrorBody>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct DisplayValues {
    screen_width: Option<f64>,
    screen_height: Option<f64>,
    screen_scale_factor: Option<f64>,
    #[serde(rename = "issues")]
    issues: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct MediaAckReply {
    ok: bool,
    error: Option<MediaErrorBody>,
}

fn media_failure(body: Option<MediaErrorBody>, fallback: &str) -> IosDeviceMediaFailure {
    let Some(body) = body else {
        return IosDeviceMediaFailure::Other(fallback.to_owned());
    };
    let message = body.message;
    if body.tunnel.as_deref() == Some("lost") {
        return IosDeviceMediaFailure::TunnelLost(message);
    }
    match body.kind.as_str() {
        "unavailable" => IosDeviceMediaFailure::Unavailable(message),
        "refused" => IosDeviceMediaFailure::Refused(message),
        "kept" => IosDeviceMediaFailure::Kept(message),
        "timeout" => IosDeviceMediaFailure::Timeout(message),
        _ => IosDeviceMediaFailure::Other(message),
    }
}

fn text(data: &[u8]) -> String {
    String::from_utf8_lossy(data).into_owned()
}

fn hex_value(digit: u8) -> Option<u8> {
    match digit {
        b'0'..=b'9' => Some(digit - b'0'),
        b'a'..=b'f' => Some(digit - b'a' + 10),
        b'A'..=b'F' => Some(digit - b'A' + 10),
        _ => None,
    }
}

impl IosDeviceGenerationJson {
    pub fn decode_media_status(data: &[u8]) -> Result<IosDeviceMediaStatus, IosDeviceMediaFailure> {
        let reply: MediaStatusReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceMediaFailure::Other("The media status reply could not be read.".into()))?;
        let status = match reply.status {
            Some(status) if reply.ok => status,
            _ => return Err(media_failure(reply.error, "The media status reply carried no status.")),
        };
        Ok(IosDeviceMediaStatus {
            running: status.running,
            listed: status.listed.unwrap_or(true),
            streams: status
                .streams
                .into_iter()
                .map(|stream| {
                    IosDeviceMediaStream::new(
                        stream.client_session_id.as_deref(),
                        stream.remote_ssrc,
                        stream.payload_type,
                    )
                })
                .collect(),
        })
    }

    pub fn decode_stream_open(data: &[u8]) -> Result<IosDeviceStreamInfo, IosDeviceMediaFailure> {
        let reply: StreamOpenReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceMediaFailure::Other("The stream reply could not be read.".into()))?;
        let info = match reply.info {
            Some(info) if reply.ok => info,
            _ => return Err(media_failure(reply.error, "The stream reply carried no information.")),
        };
        Ok(IosDeviceStreamInfo { payload_type: info.payload_type, ssrc: info.ssrc, remote_ssrc: info.remote_ssrc })
    }

    pub fn decode_audio_open(data: &[u8]) -> Result<IosDeviceAudioFormat, IosDeviceMediaFailure> {
        let reply: AudioOpenReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceMediaFailure::Other("The sound stream reply could not be read.".into()))?;
        let info = match reply.info {
            Some(info) if reply.ok => info,
            _ => return Err(media_failure(reply.error, "The sound stream reply carried no information.")),
        };
        match Self::hex_data(&info.audio_specific_config) {
            Some(config)
                if !config.is_empty() && info.sample_rate > 0 && info.channels > 0 && info.frames_per_packet > 0 =>
            {
                Ok(IosDeviceAudioFormat {
                    sample_rate: info.sample_rate,
                    channels: info.channels,
                    frames_per_packet: info.frames_per_packet,
                    audio_specific_config: config,
                    remote_ssrc: info.remote_ssrc,
                })
            }
            _ => Err(IosDeviceMediaFailure::Other("The sound stream reply carried an unusable format.".into())),
        }
    }

    /// The library's sound callback (kinds 1 unit, 2 stalled, 3 ended, 4 issue); `None` for an
    /// unknown kind.
    pub fn audio_event(
        kind: i32,
        data: &[u8],
        flags: u32,
        rtp_timestamp: u32,
        host_nanoseconds: u64,
    ) -> Option<IosDeviceAudioEvent> {
        match kind {
            1 => Some(IosDeviceAudioEvent::Unit {
                data: Bytes::copy_from_slice(data),
                rtp_timestamp,
                host_nanoseconds,
                filled: flags & 1 != 0,
            }),
            2 => Some(IosDeviceAudioEvent::Stalled(text(data))),
            3 => Some(IosDeviceAudioEvent::Ended(text(data))),
            4 => Some(IosDeviceAudioEvent::Issue(text(data))),
            _ => None,
        }
    }

    /// Bytes of an even-length lowercase or uppercase hex string; `None` otherwise.
    pub fn hex_data(hex: &str) -> Option<Vec<u8>> {
        let (pairs, rest) = hex.as_bytes().as_chunks::<2>();
        if !rest.is_empty() {
            return None;
        }
        pairs.iter().map(|[high, low]| Some(hex_value(*high)? << 4 | hex_value(*low)?)).collect()
    }

    /// The screen size and scale from the lockdown reply; a missing key is `None`, not a failure.
    pub fn decode_display(data: &[u8]) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure> {
        let reply: DisplayReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceGenerationFailure::Other("The screen size reply could not be read.".into()))?;
        let values = match reply.values {
            Some(values) if reply.ok => values,
            _ => {
                let (kind, message) = match reply.error {
                    Some(error) => (Some(error.kind), error.message),
                    None => (None, "The screen size reply carried no values.".to_owned()),
                };
                return Err(match kind.as_deref() {
                    Some("untrusted") => IosDeviceGenerationFailure::Untrusted(message),
                    Some("locked") => IosDeviceGenerationFailure::Locked(message),
                    Some("not_found") => IosDeviceGenerationFailure::NotFound(message),
                    _ => IosDeviceGenerationFailure::Other(message),
                });
            }
        };
        Ok(IosDeviceDisplayInfo {
            width_pixels: values.screen_width.map(|width| width.round() as i64),
            height_pixels: values.screen_height.map(|height| height.round() as i64),
            scale: values.screen_scale_factor,
            issues: values.issues.unwrap_or_default(),
        })
    }

    /// The answer of a stop or close: succeeds when the stop was confirmed.
    pub fn decode_media_ack(data: &[u8]) -> Result<(), IosDeviceMediaFailure> {
        let reply: MediaAckReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceMediaFailure::Other("The media stop reply could not be read.".into()))?;
        if reply.ok { Ok(()) } else { Err(media_failure(reply.error, "The media stop was not confirmed.")) }
    }

    /// The library's stream callback (kinds 1 parameter sets, 2 access unit, 3 stalled, 4 ended,
    /// 5 issue); `None` for an unknown kind or malformed parameter sets (reported as `Issue` by the
    /// caller).
    pub fn stream_event(kind: i32, data: &[u8], flags: u32, timestamp: u32) -> Option<IosDeviceStreamEvent> {
        match kind {
            1 => {
                let (vps, sps, pps) = Self::parameter_sets(data)?;
                let visible_pixels = (flags > 0 && timestamp > 0)
                    .then(|| IosDevicePixelSize { width: i64::from(flags), height: i64::from(timestamp) });
                Some(IosDeviceStreamEvent::ParameterSets { vps, sps, pps, visible_pixels })
            }
            2 => Some(IosDeviceStreamEvent::AccessUnit {
                data: Bytes::copy_from_slice(data),
                is_sync: flags & 1 != 0,
                rtp_timestamp: timestamp,
            }),
            3 => Some(IosDeviceStreamEvent::Stalled(text(data))),
            4 => Some(IosDeviceStreamEvent::Ended(text(data))),
            5 => Some(IosDeviceStreamEvent::Issue(text(data))),
            _ => None,
        }
    }

    /// Splits VPS, SPS and PPS, each prefixed by its 4-byte big-endian length; `None` unless the data
    /// is exactly those three non-empty NAL units.
    pub fn parameter_sets(data: &[u8]) -> Option<(Vec<u8>, Vec<u8>, Vec<u8>)> {
        let mut sets = Vec::new();
        let mut rest = data;
        while let Some((prefix, tail)) = rest.split_first_chunk::<4>() {
            let length = u32::from_be_bytes(*prefix) as usize;
            if length == 0 || length > tail.len() {
                return None;
            }
            let (set, remaining) = tail.split_at(length);
            sets.push(set.to_vec());
            rest = remaining;
        }
        if !rest.is_empty() {
            return None;
        }
        let [vps, sps, pps] = <[Vec<u8>; 3]>::try_from(sets).ok()?;
        Some((vps, sps, pps))
    }
}
