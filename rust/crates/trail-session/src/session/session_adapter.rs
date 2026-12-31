//! What a platform gives the Runtime: its devices, their power, and a connection per Session
//! generation.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDeleteResult, DeviceDescriptor, DeviceDiscoveryProvider, DeviceObservedState, DeviceRestartResult,
    DeviceStartResult, DeviceStopResult, HostPlatformConfiguration, HostReadinessEvidence, HostReadinessProbe,
    HostToolchainEvidence, SafeDiagnostic,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionSetupFailure, SessionTeardownReport,
};

use super::RuntimePolicy;

#[async_trait]
pub trait SessionAdapter: DeviceDiscoveryProvider {
    fn namespace(&self) -> DeviceNamespace;

    /// Bounded, read-only host probe. It may discover configured devices, but never boots one or
    /// creates a Session.
    async fn probe_host_readiness(&self) -> TrailResult<HostReadinessProbe> {
        if let HostPlatformConfiguration::NotConfigured(setup) = self.host_platform_configuration().await {
            return HostReadinessProbe::not_configured(&setup);
        }
        let devices = self.discover_devices().await?;
        HostReadinessProbe::discovery(
            &self.adapter_id(),
            self.namespace(),
            &devices,
            HostReadinessEvidence {
                toolchain: self.host_toolchain_evidence().await,
                ..HostReadinessEvidence::default()
            },
        )
    }

    /// Which toolchain this adapter resolved and how it was picked, for the probe and the doctor.
    async fn host_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        None
    }

    /// Rediscovers one device for discovery or Session creation without booting it or starting a
    /// Runner. A ready generation is fenced by its authenticated connection rather than paying
    /// for out-of-band platform rediscovery on every lease.
    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor>;

    /// Idempotently starts a stopped virtual device without acquiring a Session lease.
    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        let device = self.resolve_device(device_id).await?;
        if device.observed_state != DeviceObservedState::Started {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Session adapter cannot start the selected device.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        Ok(DeviceStartResult { device, already_started: true })
    }

    /// Like `start_device`, and with `cold_boot` the device powers on instead of restoring a saved
    /// boot snapshot. The default ignores `cold_boot`: only an adapter that restores snapshots has
    /// anything to skip.
    async fn start_device_with_cold_boot(
        &self,
        device_id: &DeviceId,
        cold_boot: bool,
    ) -> TrailResult<DeviceStartResult> {
        let _ = cold_boot;
        self.start_device(device_id).await
    }

    /// Idempotently stops a virtual device after the Runtime has fenced and retired its Session.
    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let device = self.resolve_device(device_id).await?;
        if device.observed_state != DeviceObservedState::Stopped {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Session adapter cannot stop the selected device.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        Ok(DeviceStopResult { device, already_stopped: true })
    }

    /// Deletes a virtual device from the host after the Runtime has fenced and retired its Session
    /// and stopped it. Irreversible. The default fails `capability_unavailable`.
    async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This Session adapter cannot delete the selected device.",
        )
        .detail("deviceId", device_id.as_str()))
    }

    /// Check prerequisites before interrupting any client. Only a platform with an explicit
    /// preparation step supports this operation.
    async fn check_preparation(&self, device_id: &DeviceId) -> TrailResult<()> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Select a connected iPhone on a Mac with Xcode.")
            .detail("deviceId", device_id.as_str()))
    }

    /// Runs only on an explicit request, with the device claimed and the old Session retired.
    async fn prepare_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Device preparation is unavailable.")
            .detail("deviceId", device_id.as_str()))
    }

    /// Reject an unsupported restart before the daemon drains streams or retires the Session.
    fn check_restart(&self, _device_id: &DeviceId) -> TrailResult<()> {
        Ok(())
    }

    /// Restarts a virtual device after the Runtime has fenced and retired its Session. A stopped
    /// device is only started (`was_stopped`). The default stops and starts it again; an adapter
    /// with a native guest reboot overrides it.
    async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        let stopped = self.stop_device(device_id).await?;
        let started = self.start_device(device_id).await?;
        Ok(DeviceRestartResult { device: started.device, was_stopped: stopped.already_stopped })
    }

    /// Transactionally creates a ready connection for exactly one generation.
    ///
    /// Implementations roll back every started effect on failure. The failure says whether that
    /// cleanup is certain (`resource_absence_proven`); when it is not, the Runtime quarantines the
    /// device and proves absence with `recover_session_absence` before the next generation.
    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure>;

    /// The device's power state read locally, without a platform round-trip, for the Runtime's
    /// power watch: a device that stops outside Trail (Device Hub, `simctl`) must end its Session,
    /// or a Runner host left behind can boot it again. `None` when the adapter has no such cheap
    /// read; the watch then leaves that device alone.
    ///
    /// A physical adapter answers from its in-memory presence, never a device round trip. For a
    /// device with a live generation it answers for the transport that generation rides on:
    /// transport gone is `Unavailable`, so the watch ends the Session; with no live generation,
    /// present over any transport is `Started`. Reopening belongs to the Runtime (the next lease
    /// creates the next generation); an adapter never reconnects by itself. Its presence monitor
    /// feeds the daemon's device catalog changes, so the watch reacts at once.
    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        let _ = device_id;
        None
    }

    /// A better route of the same boot than the live Session's is usable now (the cable plugged in
    /// under a Wi-Fi Session). The Runtime moves the Session to it when no action runs. Answers
    /// from memory like `live_power_state`; the default is `false`.
    async fn live_preferred_route_available(&self, device_id: &DeviceId) -> bool {
        let _ = device_id;
        false
    }

    /// True while the adapter expects a brief, self-healing Session drop (e.g. macOS switching an
    /// iOS 26 device's USB configuration for CoreMediaIO capture). `DeviceUsageKeeper` keeps
    /// `in_use` quietly while reopening instead of flashing "Reconnecting". Default is `false`.
    async fn expects_transient_reconnect(&self, device_id: &DeviceId) -> bool {
        let _ = device_id;
        false
    }

    /// For a physical device whose `live_power_state` is `Unavailable`: why, as the adapter sees
    /// it now (disconnected, no longer trusted, OS unsupported). `None` reads as disconnected.
    async fn live_unavailability(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        let _ = device_id;
        None
    }

    /// The device was out of this daemon's hands since its last generation (another Trail held it,
    /// or it was disconnected) and the next generation is about to open. What the adapter remembers
    /// about the device from before (a Runner it installed) may no longer hold and is checked again.
    /// The default remembers nothing.
    async fn device_returned(&self, device_id: &DeviceId) {
        let _ = device_id;
    }

    /// Proves that no Runner/resource from an uncertain generation remains. A physical device
    /// out of reach (disconnected) cannot be proven clean: its report carries a `device_not_ready`
    /// failure, so the quarantine keeps saying the device is disconnected.
    async fn recover_session_absence(&self, device_id: &DeviceId) -> SessionTeardownReport;

    /// Runs after all slots have reached a terminal state.
    async fn shutdown_adapter(&self) -> Vec<CleanupFailure>;
}
