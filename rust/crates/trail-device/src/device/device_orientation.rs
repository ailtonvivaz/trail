//! Turning a device.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DevicePhysicalOrientation, DeviceSessionConnection};

/// Platform capability of a Session whose device can be turned: one contract for every device,
/// foldable or not; how the platform turns it (a foldable through its fold, a classic simulator
/// through its own orientation event) is the provider's business.
#[async_trait]
pub trait DeviceOrientationConnection: DeviceSessionConnection {
    /// Holds the device in `orientation` and returns once the platform took it, without waiting for
    /// the guest to redraw; the screen geometry reports the turn.
    async fn set_device_orientation(
        &self,
        orientation: DevicePhysicalOrientation,
    ) -> TrailResult<()>;
}

pub trait HeldOrientation: Sized {
    /// An orientation a device can be held in: upright or landscape, never flat or unknown.
    fn validated_held(self) -> TrailResult<Self>;
}

impl HeldOrientation for DevicePhysicalOrientation {
    fn validated_held(self) -> TrailResult<Self> {
        match self {
            Self::Portrait | Self::PortraitUpsideDown | Self::LandscapeLeft | Self::LandscapeRight => Ok(self),
            Self::FaceUp | Self::FaceDown | Self::Unknown => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A device can be held only portrait, portraitUpsideDown, landscapeLeft or landscapeRight.",
            )
            .detail("orientation", self.as_str())),
        }
    }
}
