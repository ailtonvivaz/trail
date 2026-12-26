//! Physical devices over Wi-Fi, and the adb server they share.

use trail_base::{DeviceId, DevicePlatform, EventStream, TrailResult};
use trail_device::{PhysicalDevicePairing, PhysicalDevicePairingRequest, PhysicalDevicePairingTicket};

use super::DaemonApplication;

impl DaemonApplication {
    pub async fn start_physical_device_pairing(
        &self,
        request: PhysicalDevicePairingRequest,
    ) -> TrailResult<PhysicalDevicePairingTicket> {
        self.require_admission()?;
        self.runtime.start_physical_device_pairing(request).await
    }

    pub async fn physical_device_pairing_ticket(&self, id: &str) -> TrailResult<PhysicalDevicePairingTicket> {
        self.require_admission()?;
        self.runtime.physical_device_pairing_ticket(id).await
    }

    pub async fn cancel_physical_device_pairing(&self, id: &str) -> TrailResult<PhysicalDevicePairing> {
        self.require_admission()?;
        self.runtime.cancel_physical_device_pairing(id).await
    }

    pub async fn physical_device_pairings(&self) -> Vec<PhysicalDevicePairing> {
        self.runtime.physical_device_pairings().await
    }

    pub fn physical_device_pairing_changes(&self) -> EventStream<()> {
        self.runtime.physical_device_pairing_changes()
    }

    pub async fn is_adb_local_network_blocked(&self) -> bool {
        self.runtime.is_adb_local_network_blocked().await
    }

    pub async fn is_adb_server_restart_offered(&self) -> bool {
        self.runtime.is_adb_server_restart_offered().await
    }

    pub fn adb_local_network_evidence_changes(&self) -> EventStream<()> {
        self.runtime.adb_local_network_evidence_changes()
    }

    pub async fn connect_physical_device(
        &self,
        platform: DevicePlatform,
        address: &str,
    ) -> TrailResult<Option<DeviceId>> {
        self.require_admission()?;
        self.runtime.connect_physical_device(platform, address).await
    }

    pub async fn disconnect_physical_device(&self, platform: DevicePlatform, address: &str) -> TrailResult<()> {
        self.require_admission()?;
        self.runtime.disconnect_physical_device(platform, address).await
    }

    pub async fn disconnect_device_wireless(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_admission()?;
        self.runtime.disconnect_device_wireless(device_id).await
    }

    pub async fn use_device_over_wifi(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_admission()?;
        self.runtime.use_device_over_wifi(device_id).await
    }

    pub async fn restart_adb_server(&self) -> TrailResult<()> {
        self.require_admission()?;
        self.runtime.restart_adb_server().await
    }
}
