//! Pairing and connecting over Wi‑Fi without a cable, and the adb server's Local Network access.
//! The work is `AndroidWirelessPairing`'s and `AndroidLocalNetworkRecovery`'s; the adapter only
//! answers the Runtime's contracts with them.

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    AdbLocalNetworkEvidenceProviding, PhysicalDevicePairing, PhysicalDevicePairingAdapter,
    PhysicalDevicePairingRequest, PhysicalDevicePairingTicket, PhysicalDeviceWirelessUsing,
};

use super::AndroidDeviceAdapter;
use crate::AndroidLocalNetworkEvidence;

impl AndroidDeviceAdapter {
    /// Waits for the restart the user's Wi-Fi gesture triggered, if any.
    async fn local_network_settled(&self) {
        if let Some(recovery) = &self.local_network_recovery {
            recovery.settled().await;
        }
    }

    fn own(device_id: &DeviceId) -> TrailResult<()> {
        if device_id.namespace() == DeviceNamespace::AndroidDevice {
            Ok(())
        } else {
            Err(Self::device_not_found(device_id))
        }
    }
}

#[async_trait]
impl PhysicalDeviceWirelessUsing for AndroidDeviceAdapter {
    async fn use_wireless_connection(&self, device_id: &DeviceId) -> TrailResult<()> {
        Self::own(device_id)?;
        self.local_network_settled().await;
        self.wireless.use_wireless(device_id).await
    }
}

#[async_trait]
impl PhysicalDevicePairingAdapter for AndroidDeviceAdapter {
    async fn start_pairing(&self, request: PhysicalDevicePairingRequest) -> TrailResult<PhysicalDevicePairingTicket> {
        self.local_network_settled().await;
        self.wireless.start(&request)
    }

    async fn cancel_pairing(&self, id: &str) -> TrailResult<PhysicalDevicePairing> {
        self.wireless.cancel(id)
    }

    async fn pairing_ticket(&self, id: &str) -> Option<PhysicalDevicePairingTicket> {
        self.wireless.ticket(id)
    }

    async fn pairings(&self) -> Vec<PhysicalDevicePairing> {
        self.wireless.pairings()
    }

    /// A signal at once (a reader subscribes before it reads) and after every change.
    fn pairing_changes(&self) -> EventStream<()> {
        self.wireless.changes()
    }

    async fn connect(&self, address: &str) -> TrailResult<Option<DeviceId>> {
        self.local_network_settled().await;
        self.wireless.connect(address).await
    }

    async fn disconnect(&self, address: &str) -> TrailResult<()> {
        self.wireless.disconnect(address).await
    }

    async fn disconnect_wireless(&self, device_id: &DeviceId) -> TrailResult<()> {
        Self::own(device_id)?;
        self.wireless.disconnect_wireless(device_id).await
    }
}

#[async_trait]
impl AdbLocalNetworkEvidenceProviding for AndroidDeviceAdapter {
    async fn is_adb_local_network_blocked(&self) -> bool {
        matches!(self.wireless.local_network_evidence(), AndroidLocalNetworkEvidence::Denied(_))
    }

    async fn is_adb_server_restart_offered(&self) -> bool {
        match &self.local_network_recovery {
            Some(recovery) => recovery.is_restart_offered().await,
            None => false,
        }
    }

    fn adb_local_network_evidence_changes(&self) -> EventStream<()> {
        self.pairing_changes()
    }

    /// With the person's consent: `kill-server` + `start-server` from this daemon, then the old
    /// server's denial is forgotten.
    async fn restart_adb_server(&self) -> TrailResult<()> {
        let Some(recovery) = &self.local_network_recovery else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail has no Android SDK adb to restart the adb server with.",
            ));
        };
        recovery.restart_now().await
    }
}
