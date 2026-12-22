//! The answer of one orientation request.

use serde::Deserialize;
use trail_runtime::DevicePhysicalOrientation;

use crate::{IosDeviceGenerationJson, IosDeviceInputFailure, IosDeviceOrientationState};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OrientationReply {
    ok: bool,
    orientation: Option<String>,
    non_flat_orientation: Option<String>,
    locked: Option<bool>,
}

fn orientation_named(name: &str) -> Option<DevicePhysicalOrientation> {
    use DevicePhysicalOrientation::*;
    [Portrait, PortraitUpsideDown, LandscapeLeft, LandscapeRight, FaceUp, FaceDown, Unknown]
        .into_iter()
        .find(|orientation| orientation.as_str() == name)
}

impl IosDeviceGenerationJson {
    pub fn decode_orientation(data: &[u8]) -> Result<IosDeviceOrientationState, IosDeviceInputFailure> {
        let reply: OrientationReply = serde_json::from_slice(data)
            .map_err(|_| IosDeviceInputFailure::Other("The orientation reply could not be read.".into()))?;
        if !reply.ok {
            // Same error body as a touch.
            Self::decode_touch_ack(data)?;
            return Err(IosDeviceInputFailure::Other("The orientation was not confirmed.".into()));
        }
        let name = reply
            .orientation
            .ok_or_else(|| IosDeviceInputFailure::Other("The orientation reply carried no orientation.".into()))?;
        let current = orientation_named(&name).unwrap_or(DevicePhysicalOrientation::Unknown);
        Ok(IosDeviceOrientationState {
            orientation: current,
            non_flat_orientation: reply.non_flat_orientation.as_deref().and_then(orientation_named).unwrap_or(current),
            locked: reply.locked.unwrap_or(false),
        })
    }
}
