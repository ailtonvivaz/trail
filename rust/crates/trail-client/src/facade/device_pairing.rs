//! Pairing and connecting physical devices over the network.

use trail_api as api;
use trail_client_models::{PhysicalDeviceConnectionResult, PhysicalDevicePairing, PhysicalDevicePairingTicket};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn start_physical_device_pairing(
        &self,
        platform: api::DevicePlatform,
        method: api::PhysicalDevicePairingMethod,
        code: Option<&str>,
        address: Option<&str>,
    ) -> TrailClientResult<PhysicalDevicePairingTicket> {
        let request = api::PhysicalDevicePairingRequest {
            platform,
            method,
            code: code.map(str::to_owned),
            address: address.map(str::to_owned),
        };
        mapped(send!(self, start_physical_device_pairing, request))
    }

    pub async fn physical_device_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairingTicket> {
        let request = api::PhysicalDevicePairingReference { id: id.to_owned() };
        mapped(send!(self, get_physical_device_pairing, request))
    }

    pub async fn cancel_physical_device_pairing(&self, id: &str) -> TrailClientResult<PhysicalDevicePairing> {
        let request = api::PhysicalDevicePairingReference { id: id.to_owned() };
        mapped(send!(self, cancel_physical_device_pairing, request).pairing)
    }

    pub async fn connect_physical_device(
        &self,
        platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        let request = api::PhysicalDeviceConnectionRequest { platform, address: address.to_owned() };
        mapped(send!(self, connect_physical_device, request))
    }

    pub async fn disconnect_physical_device(
        &self,
        platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        let request =
            api::PhysicalDeviceDisconnectionRequest { platform, address: Some(address.to_owned()), device_id: None };
        mapped(send!(self, disconnect_physical_device, request))
    }

    pub async fn disconnect_device_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::PhysicalDeviceDisconnectionRequest {
            platform: api::DevicePlatform::Android,
            address: None,
            device_id: Some(device_id.to_owned()),
        };
        mapped(send!(self, disconnect_physical_device, request))
    }
}
