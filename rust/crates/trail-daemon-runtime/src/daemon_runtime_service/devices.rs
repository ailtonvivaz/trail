//! Choosing a device, turning it on and off, using it and letting it go.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;
use trail_base::this_host;

use futures_util::future::try_join_all;
use trail_base::{DeviceEnvironment, DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonDeviceFrameStore;
use trail_device::{
    DeviceDescriptor, DeviceDiscoverySnapshot, DeviceHolder, DevicePresence, DevicePresentationReceipt,
    DeviceSelectionScope, DeviceShellFrameDiagnosis, DeviceShellFrameRepairResult, DiagnosticField, HostReadinessProbe,
    HostReadinessReport, ObservationPollException, SafeDiagnostic,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{DeviceUsage, SessionOwnerRequest};
use trail_session::{DeviceControlChanges, DeviceControlHolder, SessionAdapter};
use trail_wire::{DaemonDeviceRestartResult, DaemonDeviceStartResult, DaemonDeviceStopResult};

use super::DaemonRuntimeService;

pub(super) static OWNERSHIP_LOG: Logger = Logger::new(Area::Daemon, "device-ownership");
static FRAME_LOG: Logger = Logger::new(Area::Daemon, "device-frame");

const USE_DEADLINE: Duration = Duration::from_secs(60);

fn not_listed(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotFound, "The device is not listed.").detail("deviceId", device_id.as_str())
}

fn disconnected_error(device: &DeviceDescriptor) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "The device is not connected.")
        .detail("deviceId", device.device_id.as_str())
        .detail("reason", "disconnected")
}

async fn probe(adapter: &Arc<dyn SessionAdapter>) -> TrailResult<HostReadinessProbe> {
    match adapter.probe_host_readiness().await {
        Ok(probe) => Ok(probe),
        Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
        Err(error) => HostReadinessProbe::unavailable(
            &adapter.adapter_id(),
            adapter.namespace(),
            SafeDiagnostic::new(
                "host_readiness_probe_failed",
                "A host readiness probe could not complete.",
                vec![
                    DiagnosticField::new("adapterId", adapter.adapter_id()),
                    DiagnosticField::new("cause", error.code.as_str()),
                ],
            ),
            None,
            Vec::new(),
        ),
    }
}

impl DaemonRuntimeService {
    /// The devices this daemon owns, now and after every change.
    pub fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.runtime.owned_devices()
    }

    /// Lets go of devices kept without a Session that the observation reports stopped.
    pub async fn release_ownership_of_stopped_devices(&self, snapshot: &DeviceDiscoverySnapshot) {
        let report = self.runtime.release_ownership_of_stopped_devices(snapshot).await;
        for device_id in report.released {
            OWNERSHIP_LOG.notice("Let go of a device that stopped", &[("device", LogValue::public(device_id))]);
        }
        for unconfirmed in report.unconfirmed {
            OWNERSHIP_LOG.debug(
                "Kept a device reported stopped: its state could not be read",
                &[("device", LogValue::public(unconfirmed.device_id)), ("error", LogValue::error(&unconfirmed.error))],
            );
        }
    }

    /// What the host has to use each platform, probed in parallel.
    pub async fn host_readiness(
        &self,
        poll_exceptions: Vec<ObservationPollException>,
    ) -> TrailResult<HostReadinessReport> {
        let probes = try_join_all(self.adapters.iter().map(probe)).await?;
        Ok(HostReadinessReport::new(probes, poll_exceptions))
    }

    /// The instance registry has already withdrawn this target from new Session requests.
    pub async fn retire_instance(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.runtime.retire_instance(device_id).await
    }

    pub async fn start_device(&self, device_id: &DeviceId, cold_boot: bool) -> TrailResult<DaemonDeviceStartResult> {
        let result = self.runtime.start_device(device_id, cold_boot).await?;
        let (device, reference) =
            self.refreshed_device(device_id, "Started device was omitted from refreshed discovery.").await?;
        Ok(DaemonDeviceStartResult { device, reference, already_started: result.already_started })
    }

    pub async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DaemonDeviceStopResult> {
        let _stopping = self.stopping_devices.begin(device_id);
        let result = self.runtime.stop_device(device_id).await?;
        let (device, reference) =
            self.refreshed_device(device_id, "Stopped device was omitted from refreshed discovery.").await?;
        Ok(DaemonDeviceStopResult { device, reference, already_stopped: result.already_stopped })
    }

    pub fn check_restart(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.runtime.check_restart(device_id)
    }

    /// Whether a restart of the device keeps its Session (and so its stream) alive.
    pub fn restart_keeps_session(&self, device_id: &DeviceId) -> bool {
        self.runtime.restart_keeps_session(device_id)
    }

    pub async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DaemonDeviceRestartResult> {
        let result = self.runtime.restart_device(device_id).await?;
        let (device, reference) =
            self.refreshed_device(device_id, "Restarted device was omitted from refreshed discovery.").await?;
        Ok(DaemonDeviceRestartResult { device, reference, was_stopped: result.was_stopped })
    }

    /// Current single-agent exclusive control holder for `device_id`, or `None` when free.
    pub fn device_control_holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        self.runtime.device_control_holder(device_id)
    }

    /// Includes agents between calls until their exclusive reservation expires, even if the
    /// Session has already closed.
    pub fn has_device_control_holders(&self) -> bool {
        !self.runtime.all_device_control_holders().is_empty()
    }

    /// Immediately clears any active agent's exclusive control reservation on `device_id`.
    pub fn release_device_control(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        self.runtime.release_device_control(device_id)
    }

    /// Emits devices whose exclusive agent control holder changed.
    pub fn device_control_changes(&self) -> DeviceControlChanges {
        self.runtime.device_control_changes()
    }

    /// Withdraw the ID while both the Run and agent reservations are stable. Only
    /// teardown is asynchronous. No reservation lock is held while it drains a Session.
    pub fn begin_instance_discard(
        &self,
        id: DeviceId,
        caller: Option<&SessionOwnerRequest>,
    ) -> TrailResult<impl Future<Output = TrailResult<()>> + use<>> {
        self.runtime.with_instance_discard_access(&id, caller, || self.instances.discard(id.clone()))
    }

    /// Takes a device over from the other Trail on this computer that drives it, at the user's
    /// request. Returns who had it, `None` when nobody else did.
    pub async fn take_over_device(&self, device_id: &DeviceId) -> TrailResult<Option<DeviceHolder>> {
        self.runtime.take_over_device(device_id).await
    }

    /// The device a selector names, ready to be operated on. A remembered physical device that is
    /// not connected resolves for listing and forgetting only (`resolve_known_device_selector`):
    /// every other operation reports `device_not_ready` with `reason=disconnected`.
    pub async fn resolve_device_selector(&self, selector: &str, scope: DeviceSelectionScope) -> TrailResult<DeviceId> {
        if let Ok(id) = DeviceId::parse(selector)
            && id.is_instance()
        {
            if !matches!(scope, DeviceSelectionScope::Started) {
                id.require_system()?;
            }
            return self
                .instances
                .device(&id)
                .map(|device| device.device_id)
                .ok_or_else(|| trail_instance::missing(&id));
        }
        let device = self.device_catalog.resolve(selector, scope).await?;
        if device.presence == Some(DevicePresence::Disconnected) {
            return Err(disconnected_error(&device));
        }
        Ok(device.device_id)
    }

    /// The device a selector names among everything listed, connected or not.
    pub async fn resolve_known_device_selector(&self, selector: &str) -> TrailResult<DeviceId> {
        DeviceId::check_system_selector(selector)?;
        Ok(self.device_catalog.resolve(selector, DeviceSelectionScope::Discovered).await?.device_id)
    }

    /// Removes a physical device from what Trail remembers. Refused for a virtual device (the
    /// platform keeps those), a connected one and while this daemon has a Session on the device.
    pub async fn forget_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        let snapshot = self.device_catalog.snapshot(true).await;
        let device = snapshot
            .devices
            .iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| not_listed(device_id))?;
        if !device.device_id.namespace().is_local_hardware() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Only a physical device can be forgotten; the platform keeps virtual devices.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("environment", device.environment.as_str()));
        }
        let has_session = self.runtime.session_snapshots().iter().any(|session| session.device_id == *device_id);
        if has_session || self.runtime.devices_in_use().contains(device_id) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceInUseByThisTrail,
                "This Trail is using the device. Stop using it first (trail devices release), then forget it.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        if device.presence == Some(DevicePresence::Connected) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Only a disconnected device can be forgotten.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("reason", "connected"));
        }
        if !self.known_device_tracker.forget(device_id).await? {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Trail does not remember this device.")
                .detail("deviceId", device_id.as_str()));
        }
        self.device_catalog.invalidate();
        self.known_device_changes.notify_all();
        Ok(())
    }

    /// Deletes a virtual device: "turn it off and delete it". Refused for a physical device (use
    /// `forget_device`), while another Trail holds the device and while an agent or CLI operation
    /// runs on it. A device that is on is stopped first (its Session retired like any stop).
    pub async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_deletable(device_id).await?;
        let _stopping = self.stopping_devices.begin(device_id);
        self.runtime.delete_device(device_id).await?;
        // The device left the host: the catalog topic pushes the new list (no poll).
        self.device_catalog.invalidate();
        self.device_catalog.snapshot(true).await;
        Ok(())
    }

    /// The refusals of `delete_device`, checked before anything is closed so a refused delete
    /// leaves the device's owners (mirror, holds, streams) untouched.
    pub async fn require_deletable(&self, device_id: &DeviceId) -> TrailResult<()> {
        let snapshot = self.device_catalog.snapshot(true).await;
        let device = snapshot
            .devices
            .iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| not_listed(device_id))?;
        if device_id.namespace().is_appium() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A saved Appium device is removed, not deleted: it lives on its server.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        if device.environment == DeviceEnvironment::Physical {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Only a virtual device can be deleted. To stop listing a physical device, forget it (trail devices forget).",
            )
            .detail("deviceId", device_id.as_str())
            .detail("environment", device.environment.as_str()));
        }
        if let Some(holder) = self.runtime.foreign_holder(device_id) {
            return Err(holder.in_use_error(
                device_id,
                Some(concat!(
                    "Another Trail on ",
                    this_host!(),
                    " is using this device. Ask it to let go (take over the device), then delete it."
                )),
            ));
        }
        let usage = self.runtime.device_usage().remove(device_id);
        if usage.is_some_and(|usage| usage.active_operations > 0 || usage.requested) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceInUseByThisTrail,
                "An agent or command is still working on this device. Wait for it to finish, or stop using the device, then delete it.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        Ok(())
    }

    /// Asks the daemon to use a connected physical device and keep using it; returns once it is
    /// `in_use` or `failed`, or after a minute (`device_not_ready`, the request stays).
    pub async fn use_device(&self, device_id: &DeviceId) -> TrailResult<DeviceUsage> {
        self.runtime.use_device(device_id, USE_DEADLINE).await
    }

    /// Stops using a device; false when no request stood.
    pub async fn release_device(&self, device_id: &DeviceId) -> bool {
        self.runtime.release_device(device_id).await
    }

    /// The use axis of every device with a Session slot or a request (memory only).
    pub fn device_usage(&self) -> HashMap<DeviceId, DeviceUsage> {
        self.runtime.device_usage()
    }

    /// The physical devices somebody asked to use (memory only).
    pub fn devices_in_use(&self) -> HashSet<DeviceId> {
        self.runtime.devices_in_use()
    }

    /// A signal each time a use request or its state changed.
    pub fn usage_changes(&self) -> EventStream<()> {
        self.runtime.usage_changes()
    }

    pub async fn present_device(&self, device_id: &DeviceId) -> TrailResult<DevicePresentationReceipt> {
        self.runtime.present_device(device_id).await
    }

    /// Hardware profiles whose shell art Trail downloaded (the `deviceArt` topic).
    pub async fn downloaded_shell_art(&self) -> Vec<String> {
        self.runtime.downloaded_shell_art().await
    }

    /// Yields after each shell art download lands.
    pub fn shell_art_changes(&self) -> EventStream<()> {
        self.runtime.shell_art_changes()
    }

    /// Why the device has, or lacks, its shell. Host metadata only: no Session.
    pub async fn diagnose_device_frame(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis> {
        self.runtime.diagnose_shell_frame(device_id).await
    }

    /// Rewrites the device's host configuration so it has its shell (only when `confirmed`), then
    /// drops the cached frame so the next request resolves the repaired shell.
    pub async fn repair_device_frame(
        &self,
        device_id: &DeviceId,
        confirmed: bool,
        cache: &DaemonDeviceFrameStore,
    ) -> TrailResult<DeviceShellFrameRepairResult> {
        let result = self.runtime.repair_shell_frame(device_id, confirmed).await?;
        if result.applied {
            cache.invalidate(device_id);
            FRAME_LOG.notice("Device shell frame repaired", &[("device", LogValue::public(device_id.clone()))]);
        }
        Ok(result)
    }
}
