//! Turning the device by command (iOS 27 and later).

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_device::{DeviceOrientationConnection, HeldOrientation, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::{IosDeviceOrientationRequest, IosDeviceOrientationState};
use trail_logging::LogValue;
use trail_runtime::DevicePhysicalOrientation;

use super::{IosDeviceSessionConnection, LOG};

impl IosDeviceSessionConnection {
    async fn orientation_request(
        &self,
        request: IosDeviceOrientationRequest,
    ) -> TrailResult<IosDeviceOrientationState> {
        match self.generation.orientation(request).await {
            Ok(state) => {
                LOG.debug(
                    "physical device orientation",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("request", LogValue::public(request as i32)),
                        ("orientation", LogValue::public(state.orientation.as_str())),
                        ("nonFlat", LogValue::public(state.non_flat_orientation.as_str())),
                        ("locked", LogValue::public(state.locked)),
                    ],
                );
                Ok(state)
            }
            Err(failure) => {
                let delivered = usize::from(request != IosDeviceOrientationRequest::Read);
                let context = [TrailErrorDetail::new("capability", "orientation")];
                Err(self.input_failure(failure, delivered, &context))
            }
        }
    }
}

#[async_trait]
impl DeviceOrientationConnection for IosDeviceSessionConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        if !self.supports_command_rotation {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Rotating the device by command is not supported on iOS 26. Turn the device physically instead.",
            )
            .retryable(false)
            .detail("deviceId", self.device_id.as_str())
            .detail("reason", PhysicalDeviceDiagnostic::OsVersionUnsupported.as_str()));
        }
        let target = orientation.validated_held()?;
        let Some(request) = IosDeviceOrientationRequest::setting(target) else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical iPhone is set to portrait, portraitUpsideDown, landscapeLeft or landscapeRight.",
            )
            .retryable(false)
            .detail("requested", target.as_str()));
        };
        // The device keeps a set it answered without applying (the user's Portrait Orientation
        // Lock) and applies it when the lock goes off, so one ask, never a second one to "make
        // sure".
        let state = self.orientation_request(request).await?;
        self.orientation_watch.record(state.non_flat_orientation);
        if state.non_flat_orientation != target {
            // With the lock on, the device answers every turn without turning and its `locked`
            // flag still reads false: the lock cannot be told from another refusal, so the message
            // names it as the likely cause.
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The physical iPhone did not reach the requested orientation. Its Portrait Orientation Lock may be \
                 on: ask the user to turn it off in Control Center. Read the screen before turning it again.",
            )
            .retryable(false)
            .detail("requested", target.as_str())
            .detail("reached", state.non_flat_orientation.as_str()));
        }
        Ok(())
    }
}
