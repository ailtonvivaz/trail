//! Who holds exclusive control of a device.

use trail_api as api;

use super::send;
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    /// The single agent holding exclusive control of the device now, if any.
    pub async fn device_control(&self, device_id: &str) -> TrailClientResult<api::DeviceControlResponse> {
        self.validate_operation_identity(device_id)?;
        Ok(send!(self, get_device_control, api::DeviceControlRequest { device_id: device_id.to_owned() }))
    }

    /// Clears the control an agent reserved on the device: the person takes it over.
    pub async fn release_device_control(
        &self,
        device_id: &str,
    ) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        self.validate_operation_identity(device_id)?;
        Ok(send!(self, release_device_control, api::DeviceControlReleaseRequest { device_id: device_id.to_owned() }))
    }
}
