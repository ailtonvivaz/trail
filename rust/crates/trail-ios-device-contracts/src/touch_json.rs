//! The answer of one touch send.

use std::time::Duration;

use serde::Deserialize;

use crate::{IosDeviceGenerationJson, IosDeviceInputFailure};

#[derive(Deserialize)]
struct TouchReply {
    ok: bool,
    #[serde(default, rename = "elapsedSinceSendNs")]
    elapsed_since_send_ns: u64,
    error: Option<ErrorBody>,
}

#[derive(Deserialize)]
struct ErrorBody {
    kind: String,
    message: String,
    /// `"alive"` | `"lost"` when the library proved the tunnel after dropping a link; `lost` beats
    /// the kind.
    tunnel: Option<String>,
}

impl IosDeviceGenerationJson {
    /// Time since the successful report started writing. A control with no contact timing
    /// contributes no time to a gesture interval.
    pub fn decode_touch_ack(data: &[u8]) -> Result<Duration, IosDeviceInputFailure> {
        let reply: TouchReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceInputFailure::Other("The touch reply could not be read.".into()))?;
        if reply.ok {
            return Ok(Duration::from_nanos(reply.elapsed_since_send_ns));
        }
        let Some(error) = reply.error else {
            return Err(IosDeviceInputFailure::Other("The touch was not confirmed.".into()));
        };
        if error.tunnel.as_deref() == Some("lost") {
            return Err(IosDeviceInputFailure::TunnelLost(error.message));
        }
        Err(match error.kind.as_str() {
            "unavailable" => IosDeviceInputFailure::Unavailable(error.message),
            "timeout" => IosDeviceInputFailure::Timeout(error.message),
            "rejected" => IosDeviceInputFailure::Rejected(error.message),
            _ => IosDeviceInputFailure::Other(error.message),
        })
    }
}
