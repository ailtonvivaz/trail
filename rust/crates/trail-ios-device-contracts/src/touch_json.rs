//! The answer of one touch send.

use serde::Deserialize;

use crate::{IosDeviceGenerationJson, IosDeviceInputFailure};

#[derive(Deserialize)]
struct TouchReply {
    ok: bool,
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
    /// The answer of one touch send: succeeds when the HID send completed.
    pub fn decode_touch_ack(data: &[u8]) -> Result<(), IosDeviceInputFailure> {
        let reply: TouchReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceInputFailure::Other("The touch reply could not be read.".into()))?;
        if reply.ok {
            return Ok(());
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
