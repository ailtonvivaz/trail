//! How a failure of the device's log tools is told to the caller.

use trail_base::{DeviceId, TrailError};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceServiceFailure,
};
use trail_logging::LogValue;

use crate::{IosDeviceCallError, IosDeviceToolsLog};

pub struct IosDeviceLogsErrors;

impl IosDeviceLogsErrors {
    pub fn trail_error(failure: &IosDeviceServiceFailure, operation: &str, device_id: &DeviceId) -> TrailError {
        IosDeviceToolsLog::LOGS.debug(
            "device log operation failed",
            &[
                ("device", LogValue::id(device_id.as_str())),
                ("operation", LogValue::private(operation)),
                ("failure", LogValue::private(failure.message())),
            ],
        );
        IosDeviceFailureContainment::trail_error(
            failure,
            IosDeviceCallKind::Read,
            device_id,
            true,
            IosDeviceFailureContext::Other,
            PhysicalDeviceDiagnostic::OsVersionUnsupported,
            &[],
            None,
        )
    }

    /// Any error of a device log operation: a `TrailError` and a service failure keep their meaning.
    pub fn map(error: IosDeviceCallError, operation: &str, device_id: &DeviceId) -> TrailError {
        match error {
            IosDeviceCallError::Trail(error) => error,
            IosDeviceCallError::Service(failure) => Self::trail_error(&failure, operation, device_id),
        }
    }
}
