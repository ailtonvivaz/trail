//! Wire format of the device library's JSON answers, decoded here so it is tested without the
//! device. The media, touch and orientation replies are further `impl` blocks of the same type.

use serde::Deserialize;
use trail_device::{DeviceLockState, DeviceTransport};

use crate::{IosDeviceGenerationEvent, IosDeviceGenerationFailure, IosDeviceGenerationInfo};

pub struct IosDeviceGenerationJson;

#[derive(Deserialize)]
struct OpenReply {
    ok: bool,
    info: Option<Info>,
    error: Option<ErrorBody>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Info {
    transport: String,
    rsd_port: i64,
    services: Vec<String>,
    lock: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PingReply {
    ok: bool,
    elapsed_ms: Option<i64>,
    error: Option<ErrorBody>,
}

#[derive(Deserialize)]
struct ErrorBody {
    kind: String,
    message: String,
}

fn failure(body: Option<ErrorBody>, fallback: &str) -> IosDeviceGenerationFailure {
    let (kind, message) = match body {
        Some(body) => (Some(body.kind), body.message),
        None => (None, fallback.to_owned()),
    };
    match kind.as_deref() {
        Some("untrusted") => IosDeviceGenerationFailure::Untrusted(message),
        Some("locked") => IosDeviceGenerationFailure::Locked(message),
        Some("not_found") => IosDeviceGenerationFailure::NotFound(message),
        Some("unavailable") => IosDeviceGenerationFailure::Unavailable(message),
        _ => IosDeviceGenerationFailure::Other(message),
    }
}

impl IosDeviceGenerationJson {
    pub fn decode_open(data: &[u8]) -> Result<IosDeviceGenerationInfo, IosDeviceGenerationFailure> {
        let reply: OpenReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceGenerationFailure::Other("The session reply could not be read.".into()))?;
        let info = match reply.info {
            Some(info) if reply.ok => info,
            _ => return Err(failure(reply.error, "The session reply carried no information.")),
        };
        let transport = DeviceTransport::from_raw(&info.transport)
            .ok_or_else(|| IosDeviceGenerationFailure::Other("The session reply named an unknown transport.".into()))?;
        Ok(IosDeviceGenerationInfo {
            transport,
            rsd_port: info.rsd_port,
            services: info.services,
            lock_state: Self::lock_state_named(&info.lock),
        })
    }

    /// Returns the round trip in milliseconds.
    pub fn decode_ping(data: &[u8]) -> Result<i64, IosDeviceGenerationFailure> {
        let reply: PingReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceGenerationFailure::Other("The ping reply could not be read.".into()))?;
        match reply.elapsed_ms {
            Some(elapsed) if reply.ok => Ok(elapsed),
            _ => Err(failure(reply.error, "The ping reply carried no answer.")),
        }
    }

    /// The library's integer lock state (0 unknown, 1 unlocked, 2 locked).
    pub fn lock_state(code: i32) -> Option<DeviceLockState> {
        match code {
            1 => Some(DeviceLockState::Unlocked),
            2 => Some(DeviceLockState::Locked),
            _ => None,
        }
    }

    /// The library's event code (1 lock changed, 2 tunnel lost, 3 issue with its detail); `None` for
    /// an unknown one.
    pub fn event(code: i32, detail: Option<&str>) -> Option<IosDeviceGenerationEvent> {
        match code {
            1 => Some(IosDeviceGenerationEvent::LockChanged),
            2 => Some(IosDeviceGenerationEvent::TunnelLost),
            3 => Some(IosDeviceGenerationEvent::Issue(detail.unwrap_or("unspecified").to_owned())),
            _ => None,
        }
    }

    pub fn lock_state_named(name: &str) -> Option<DeviceLockState> {
        match name {
            "unlocked" => Some(DeviceLockState::Unlocked),
            "locked" => Some(DeviceLockState::Locked),
            _ => None,
        }
    }
}
