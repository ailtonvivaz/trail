//! Turns a classic (non-virtual-machine) iOS Simulator the way Simulator.app does: a
//! device-orientation GSEvent sent to the guest's `PurpleWorkspacePort`, which GraphicsServices
//! hands to backboardd. A virtual-machine device (iPhone Duo) takes Device Hub's orientation
//! control instead (`IosVirtualMachineControl`).
//!
//! Wire format from idb `SimulatorApp/GSEvent.h` (MIT, Meta) as used by serve-sim
//! `HIDInjector.sendOrientation` (Apache-2.0).

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::PlatformObject;
use trail_runtime::DevicePhysicalOrientation;

use crate::native::{SimulatorConnectionFailure, lookup_simulator_service, send_mach_message};

const EVENT_TYPE_DEVICE_ORIENTATION_CHANGED: u32 = 50;
const EVENT_HOST_FLAG: u32 = 0x20000;
const MESSAGE_ID: u32 = 0x7B;
/// `align4(4 + 0x6B)`: a GSEvent with a 4-byte orientation payload.
const MESSAGE_SIZE: u32 = 108;
/// `MACH_MSG_TYPE_COPY_SEND`.
const COPY_SEND: u32 = 19;

pub struct IosSimulatorPurpleOrientation;

impl IosSimulatorPurpleOrientation {
    pub const PORT: &'static str = "PurpleWorkspacePort";

    /// UIDeviceOrientation values the guest's GraphicsServices accepts (3 is the device turned
    /// with its top to the left: the guest's geometry then reads landscape-left; serve-sim's
    /// names follow the interface instead).
    pub fn value(orientation: DevicePhysicalOrientation) -> TrailResult<u32> {
        match orientation {
            DevicePhysicalOrientation::Portrait => Ok(1),
            DevicePhysicalOrientation::PortraitUpsideDown => Ok(2),
            DevicePhysicalOrientation::LandscapeLeft => Ok(3),
            DevicePhysicalOrientation::LandscapeRight => Ok(4),
            DevicePhysicalOrientation::FaceUp
            | DevicePhysicalOrientation::FaceDown
            | DevicePhysicalOrientation::Unknown => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The simulator can be turned only upright or to a landscape orientation.",
            )
            .detail("orientation", orientation.as_str())),
        }
    }

    /// The message as 32-bit words, without the destination port: the header, then the event type
    /// at byte 0x18, the record info size at 0x48 and the payload at 0x4C.
    pub(crate) fn message(value: u32) -> [u32; 28] {
        let mut words = [0; 28];
        words[0] = COPY_SEND;
        words[1] = MESSAGE_SIZE;
        words[5] = MESSAGE_ID;
        words[0x18 / 4] = EVENT_TYPE_DEVICE_ORIENTATION_CHANGED | EVENT_HOST_FLAG;
        words[0x48 / 4] = 4;
        words[0x4C / 4] = value;
        words
    }

    /// Sends the turn to the booted `device` (a CoreSimulator `SimDevice`). Returns once the
    /// message is queued; the guest's screen geometry reports the effect. It blocks on the
    /// CoreSimulator lookup.
    pub fn send(orientation: DevicePhysicalOrientation, device: &PlatformObject) -> TrailResult<()> {
        let value = Self::value(orientation)?;
        let port = lookup_simulator_service(device, Self::PORT).map_err(|failure| match failure {
            SimulatorConnectionFailure::NotPublished(cause) => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator does not publish its orientation port.",
            )
            .retryable(true)
            .detail("service", Self::PORT)
            .detail("cause", cause),
            _ => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "CoreSimulator does not expose guest service lookup.",
            ),
        })?;
        send_mach_message(&Self::message(value), port).map_err(|result| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator did not take the orientation event.")
                .retryable(true)
                .detail("kern_return", result.to_string())
        })
    }
}
