//! Physical devices over Wi-Fi: pairing, connecting and the adb server they share.

use std::sync::Arc;

use trail_base::{
    DeviceId, DeviceNamespace, DevicePlatform, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of,
    merged_signals,
};
use trail_device::{
    AdbLocalNetworkEvidenceProviding, PhysicalDevicePairing, PhysicalDevicePairingAdapter,
    PhysicalDevicePairingRequest, PhysicalDevicePairingTicket, PhysicalDeviceWirelessUsing,
};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, ConfirmationScope, SessionCallConfirmation};
use trail_session::SessionAdapter;

use super::DaemonRuntimeService;

const ADB_SERVER_RESTART_SUMMARY: &str = "Restarting the adb server disconnects other programs that use adb for about a second; they reconnect by themselves.";

fn unknown_pairing() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "There is no such pairing attempt; it may have ended a while ago.")
        .detail("field", "id")
}

impl DaemonRuntimeService {
    fn adapters_as<C: ?Sized + 'static>(&self) -> impl Iterator<Item = (&Arc<dyn SessionAdapter>, Arc<C>)> {
        self.adapters.iter().filter_map(|adapter| Some((adapter, capability_of::<C, _>(adapter)?)))
    }

    fn pairing_adapter(&self, platform: DevicePlatform) -> TrailResult<Arc<dyn PhysicalDevicePairingAdapter>> {
        self.adapters_as::<dyn PhysicalDevicePairingAdapter>()
            .find(|(adapter, _)| adapter.namespace().platform() == platform)
            .map(|(_, pairing)| pairing)
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Physical devices of this platform cannot be paired or connected over the network.",
                )
                .detail("platform", platform.as_str())
            })
    }

    /// The adapter that switches a platform's physical devices to Wi-Fi from their cable: Android
    /// through its pairing adapter, an iPhone through its lockdown switches.
    fn wireless_adapter(&self, namespace: DeviceNamespace) -> TrailResult<Arc<dyn PhysicalDeviceWirelessUsing>> {
        self.adapters_as::<dyn PhysicalDeviceWirelessUsing>()
            .find(|(adapter, _)| adapter.namespace() == namespace)
            .map(|(_, wireless)| wireless)
            .ok_or_else(|| {
                TrailError::new(TrailErrorCode::CapabilityUnavailable, "This device cannot be switched to Wi‑Fi.")
                    .detail("platform", namespace.platform().as_str())
            })
    }

    pub async fn start_physical_device_pairing(
        &self,
        request: PhysicalDevicePairingRequest,
    ) -> TrailResult<PhysicalDevicePairingTicket> {
        self.local_network.grant();
        self.pairing_adapter(request.platform)?.start_pairing(request).await
    }

    /// One attempt, with its QR payload while it waits for the scan.
    pub async fn physical_device_pairing_ticket(&self, id: &str) -> TrailResult<PhysicalDevicePairingTicket> {
        for (_, adapter) in self.adapters_as::<dyn PhysicalDevicePairingAdapter>() {
            if let Some(ticket) = adapter.pairing_ticket(id).await {
                return Ok(ticket);
            }
        }
        Err(unknown_pairing())
    }

    pub async fn cancel_physical_device_pairing(&self, id: &str) -> TrailResult<PhysicalDevicePairing> {
        for (_, adapter) in self.adapters_as::<dyn PhysicalDevicePairingAdapter>() {
            if adapter.pairing_ticket(id).await.is_some() {
                return adapter.cancel_pairing(id).await;
            }
        }
        Err(unknown_pairing())
    }

    /// Every attempt that is running or ended recently, across platforms, without secrets.
    pub async fn physical_device_pairings(&self) -> Vec<PhysicalDevicePairing> {
        let mut all = Vec::new();
        for (_, adapter) in self.adapters_as::<dyn PhysicalDevicePairingAdapter>() {
            all.extend(adapter.pairings().await);
        }
        all.sort_by(|a, b| a.started_at.cmp(&b.started_at).then_with(|| a.id.cmp(&b.id)));
        all
    }

    /// A signal each time an attempt may have changed.
    pub fn physical_device_pairing_changes(&self) -> EventStream<()> {
        merged_signals(
            self.adapters_as::<dyn PhysicalDevicePairingAdapter>()
                .map(|(_, adapter)| adapter.pairing_changes())
                .collect(),
        )
    }

    pub async fn is_adb_local_network_blocked(&self) -> bool {
        for (_, provider) in self.adapters_as::<dyn AdbLocalNetworkEvidenceProviding>() {
            if provider.is_adb_local_network_blocked().await {
                return true;
            }
        }
        false
    }

    pub async fn is_adb_server_restart_offered(&self) -> bool {
        for (_, provider) in self.adapters_as::<dyn AdbLocalNetworkEvidenceProviding>() {
            if provider.is_adb_server_restart_offered().await {
                return true;
            }
        }
        false
    }

    pub fn adb_local_network_evidence_changes(&self) -> EventStream<()> {
        merged_signals(
            self.adapters_as::<dyn AdbLocalNetworkEvidenceProviding>()
                .map(|(_, provider)| provider.adb_local_network_evidence_changes())
                .collect(),
        )
    }

    pub async fn connect_physical_device(
        &self,
        platform: DevicePlatform,
        address: &str,
    ) -> TrailResult<Option<DeviceId>> {
        self.local_network.grant();
        self.pairing_adapter(platform)?.connect(address).await
    }

    pub async fn disconnect_physical_device(&self, platform: DevicePlatform, address: &str) -> TrailResult<()> {
        self.pairing_adapter(platform)?.disconnect(address).await
    }

    pub async fn disconnect_device_wireless(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.pairing_adapter(device_id.namespace().platform())?.disconnect_wireless(device_id).await
    }

    pub async fn use_device_over_wifi(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.local_network.grant();
        self.wireless_adapter(device_id.namespace())?.use_wireless_connection(device_id).await
    }

    /// Restarts the adb server through the first adapter that owns one. No such adapter (no Android
    /// SDK, so no adb) is `capability_unavailable`.
    ///
    /// Disturbs every program that shares the server, so the daemon itself refuses without the
    /// person's confirmation (`Trail-Confirm: true`, `SessionCallConfirmation`), whatever the client
    /// checked before: nothing is restarted, `confirmation_required` names the effect.
    pub async fn restart_adb_server(&self) -> TrailResult<()> {
        if !SessionCallConfirmation::is_confirmed() {
            return Err(ConfirmationRequest {
                scope: ConfirmationScope::EveryCall,
                ..ConfirmationRequest::new(ConfirmableEffect::ADB_SERVER_RESTART, ADB_SERVER_RESTART_SUMMARY)
            }
            .required_error());
        }
        let provider = self.adapters_as::<dyn AdbLocalNetworkEvidenceProviding>().next().map(|(_, provider)| provider);
        let provider = provider.ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail has no adb to restart: install the Android SDK platform-tools.",
            )
            .detail("capability", "adbServer")
        })?;
        provider.restart_adb_server().await
    }
}
