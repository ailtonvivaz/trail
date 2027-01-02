//! Devices: choosing one, its life cycle, and who uses it.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::sync::Arc;

use futures_util::future::{join, join_all};
use trail_base::{
    DeviceEnvironment, DeviceId, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, merged_signals,
};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_daemon_services::SessionHoldReleaseReason;
use trail_device::{DeviceDiscoverySnapshot, DeviceHolder, DevicePresentationReceipt, DeviceSelectionScope};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{DeviceUsage, SessionOwnerRequest};
use trail_session::DeviceControlHolder;
use trail_wire::{
    DaemonDeviceRestartResult, DaemonDeviceStartResult, DaemonDeviceStopResult, DaemonSessionProbeResult,
    DeviceDriverEntry, DeviceUsageClient, DeviceUsageProjection,
};

use super::DaemonApplication;
use crate::DeviceTransition;

static USE_LOG: Logger = Logger::new(Area::Daemon, "device-use");

#[async_trait::async_trait]
impl trail_instance::InstanceLifecycle for DaemonApplication {
    async fn started(&self, instance: &trail_instance::Instance) {
        if instance.operations.iter().any(|op| op == "get_sound_output") {
            self.sound_outputs.controller.instance_started(&instance.device_id).await;
        }
    }

    async fn retire(&self, id: &DeviceId) -> TrailResult<()> {
        // Not admission: a stopping daemon refuses new work but still has to end the apps it opened.
        let _work = self.track_work();
        self.sound_outputs.controller.instance_stopped(id).await;
        self.transition_device(id, "instance.discard", false, |runtime, id| async move {
            runtime.retire_instance(&id).await
        })
        .await
    }
}

fn projection(usage: Option<DeviceUsage>, drivers: Vec<DeviceDriverEntry>) -> DeviceUsageProjection {
    DeviceUsageProjection {
        usage: usage.unwrap_or_else(DeviceUsage::free),
        clients: drivers
            .into_iter()
            .map(|driver| DeviceUsageClient { author: driver.author, active: driver.active })
            .collect(),
    }
}

impl DaemonApplication {
    /// The other Trail holding each device of `snapshot` (the catalog's `holder`).
    pub fn device_holders(&self, snapshot: &DeviceDiscoverySnapshot) -> HashMap<DeviceId, DeviceHolder> {
        self.runtime.device_holders(snapshot)
    }

    /// A signal each time a holder or the set of devices being stopped changes: what re-projects
    /// the devices topic without a new discovery.
    pub fn device_projection_changes(&self) -> EventStream<()> {
        merged_signals(vec![
            self.runtime.holder_changes(),
            self.runtime.stopping_changes(),
            self.runtime.usage_changes(),
            self.device_drivers.all_changes(),
        ])
    }

    /// The use axis and the clients of every device that has either, for the catalog. Reads memory
    /// only: it never discovers, opens or wakes a device. A device missing from it is free.
    pub fn device_usage_projections(&self) -> HashMap<DeviceId, DeviceUsageProjection> {
        let mut usage = self.runtime.device_usage();
        let mut drivers = self.device_drivers.all_drivers();
        let devices: HashSet<DeviceId> = usage.keys().chain(drivers.keys()).cloned().collect();
        devices
            .into_iter()
            .map(|device_id| {
                let projection = projection(usage.remove(&device_id), drivers.remove(&device_id).unwrap_or_default());
                (device_id, projection)
            })
            .collect()
    }

    /// One device's projection, free when nothing is known of it.
    pub fn device_usage_projection(&self, device_id: &DeviceId) -> DeviceUsageProjection {
        projection(self.runtime.device_usage().remove(device_id), self.device_drivers.drivers(device_id))
    }

    /// Asks the daemon to use a connected physical device and keep using it (`device-uses`).
    pub async fn use_device(&self, device_id: &DeviceId) -> TrailResult<DeviceUsageProjection> {
        let _work = self.admit_work()?;
        device_id.require_system()?;
        self.runtime.use_device(device_id).await?;
        Ok(self.device_usage_projection(device_id))
    }

    /// Stops using a device; false when no request stood.
    pub async fn release_device(&self, device_id: &DeviceId) -> TrailResult<bool> {
        self.require_admission()?;
        device_id.require_system()?;
        Ok(self.runtime.release_device(device_id).await)
    }

    /// A signal each time a device may have become reachable.
    pub fn device_availability_changes(&self) -> EventStream<()> {
        self.runtime.device_availability_changes()
    }

    /// A signal each time an unavailable device reading may answer.
    pub fn device_reading_recoveries(&self) -> EventStream<()> {
        self.runtime.device_reading_recoveries()
    }

    pub async fn resolve_device_selector(&self, selector: &str, scope: DeviceSelectionScope) -> TrailResult<DeviceId> {
        self.require_admission()?;
        self.runtime.resolve_device_selector(selector, scope).await
    }

    /// The device a selector names among everything listed, connected or not (forgetting).
    pub async fn resolve_known_device_selector(&self, selector: &str) -> TrailResult<DeviceId> {
        self.require_admission()?;
        self.runtime.resolve_known_device_selector(selector).await
    }

    /// Removes a physical device from what Trail remembers; the catalog topic pushes the new list.
    pub async fn forget_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_admission()?;
        device_id.require_system()?;
        self.runtime.forget_device(device_id).await
    }

    /// Turns a virtual device off when it is on and deletes it. Every owner retained above the
    /// device's Session is closed first, exactly like a stop; the catalog topic pushes the new
    /// list.
    pub async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.require_admission()?;
        device_id.require_system()?;
        // Refusals first: a refused delete must not close the device's owners.
        self.runtime.require_deletable(device_id).await?;
        // "Turn off, then delete": a device that is on goes through the same stop as `devices
        // stop`, which ends the screen streams, holds and observers first. A stopped device only
        // answers `already_stopped`.
        self.stop_device(device_id).await?;
        let _work = self.admit_work()?;
        let crashes = self.crashes.clone();
        self.transition_device(device_id, "delete", false, |runtime, device_id| async move {
            crashes.expecting_device_exit(&device_id, runtime.delete_device(&device_id)).await
        })
        .await
    }

    pub async fn start_device(&self, device_id: &DeviceId, cold_boot: bool) -> TrailResult<DaemonDeviceStartResult> {
        self.require_admission()?;
        device_id.require_system()?;
        self.runtime.start_device(device_id, cold_boot).await
    }

    pub async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DaemonDeviceStopResult> {
        self.require_admission()?;
        device_id.require_system()?;
        let _work = self.admit_work()?;
        let crashes = self.crashes.clone();
        self.transition_device(device_id, "stop", false, |runtime, device_id| async move {
            crashes.expecting_device_exit(&device_id, runtime.stop_device(&device_id)).await
        })
        .await
    }

    /// Only this directed operation prepares the device. A failed reconnect may still have
    /// changed the image, so the Doctor reads again on every outcome.
    pub async fn prepare_device(&self, device_id: &DeviceId, confirmed: bool) -> TrailResult<()> {
        let work = self.admit_work()?;
        if !confirmed {
            return Err(TrailError::new(
                TrailErrorCode::ConfirmationRequired,
                "Confirm that Trail may use Xcode to prepare this iPhone and reconnect its clients.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("operation", "device_prepare"));
        }
        let signal = self.preparation_signal.clone();
        let finished = trail_base::OnDrop::new(move || signal.notify_all());
        self.runtime.check_preparation(device_id).await?;
        let application = self
            .me
            .upgrade()
            .ok_or_else(|| TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is stopping."))?;
        let target = device_id.clone();
        // Once the transition starts, finish reopening and notify observers even if the
        // requesting client disconnects while Xcode is working. The permit goes along, so the
        // daemon is not replaced halfway.
        tokio::spawn(async move {
            let _work = work;
            let _finished = finished;
            application
                .transition_device(&target, "prepare", false, |runtime, device_id| async move {
                    runtime.prepare_device(&device_id).await
                })
                .await
        })
        .await
        .map_err(|error| {
            USE_LOG.debug("Device preparation ended early", &[("error", LogValue::error(&error))]);
            TrailError::new(
                TrailErrorCode::Internal,
                "Device preparation ended early. Check the device with trail doctor.",
            )
        })?
    }

    /// Restarts the device. When its Session restarts inside itself (Android Emulator), the screen
    /// streams and Session holds live through the reboot, so the mirror shows the boot; what reads
    /// the guest (logs, network, video, location, app context) is drained. Otherwise, exactly like
    /// a stop: no stream, hold or observation survives the reboot.
    pub async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DaemonDeviceRestartResult> {
        self.require_admission()?;
        device_id.require_system()?;
        self.runtime.check_restart(device_id)?;
        let keeps_session = self.runtime.restart_keeps_session(device_id);
        let _work = self.admit_work()?;
        let crashes = self.crashes.clone();
        self.transition_device(device_id, "restart", keeps_session, |runtime, device_id| async move {
            crashes.expecting_device_exit(&device_id, runtime.restart_device(&device_id)).await
        })
        .await
    }

    /// Takes the device over from the other Trail on this computer that drives it (the user asked).
    /// This daemon's own owners are untouched: the device was not theirs to lose.
    pub async fn take_over_device(&self, device_id: &DeviceId) -> TrailResult<Option<DeviceHolder>> {
        let work = self.admit_work()?;
        device_id.require_system()?;
        let previous = self.runtime.take_over_device(device_id).await?;
        // A physical device taken over is a device the user wants to use. The list shows it
        // opening. Pass the permit to the task so retirement cannot race its first poll.
        if previous.is_some() && device_id.namespace().environment() == DeviceEnvironment::Physical {
            let (runtime, device_id) = (self.runtime.clone(), device_id.clone());
            tokio::spawn(async move {
                let _work = work;
                if let Err(error) = runtime.use_device(&device_id).await {
                    USE_LOG.debug(
                        "Use after take over did not settle",
                        &[
                            ("device.id", LogValue::private(device_id.as_str())),
                            ("error.code", LogValue::public(error.code)),
                        ],
                    );
                }
            });
        }
        Ok(previous)
    }

    /// The single agent currently holding exclusive control of `device_id`, or `None` when free.
    pub fn device_control_holder(&self, device_id: &DeviceId) -> TrailResult<Option<DeviceControlHolder>> {
        self.require_admission()?;
        Ok(self.runtime.device_control_holder(device_id))
    }

    /// Immediately clears any active agent's exclusive control reservation on `device_id` (human
    /// Take Over), with its lingering grace in the device drivers so clients update at once.
    /// Whatever drives the device by itself (a Scenario) is cancelled first: it would keep the
    /// device otherwise.
    pub async fn release_device_control(&self, device_id: &DeviceId) -> TrailResult<Option<DeviceControlHolder>> {
        self.require_admission()?;
        join_all(self.features.iter().map(|feature| feature.yield_device(device_id))).await;
        let previous = self.runtime.release_device_control(device_id);
        if let Some(previous) = &previous {
            self.device_drivers.clear_grace(device_id, &previous.client_instance_id);
            self.sound_outputs.controller.agent_finished(device_id).await;
        }
        Ok(previous)
    }

    pub async fn probe_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonSessionProbeResult> {
        let _work = self.admit_work()?;
        self.runtime.probe_session(device_id, owner).await
    }

    pub async fn present_device(&self, device_id: &DeviceId) -> TrailResult<DevicePresentationReceipt> {
        self.require_admission()?;
        device_id.require_system()?;
        self.runtime.present_device(device_id).await
    }

    /// A lifecycle transition of one device. Runtime admission is fenced
    /// immediately: the provider cannot run until its removed slot has drained, while the daemon
    /// concurrently closes every owner retained above that slot. The caller holds the work permit.
    async fn transition_device<T, F, Fut>(
        &self,
        device_id: &DeviceId,
        operation: &'static str,
        keeps_session: bool,
        runtime_transition: F,
    ) -> TrailResult<T>
    where
        T: Send + 'static,
        F: FnOnce(Arc<DaemonRuntimeService>, DeviceId) -> Fut,
        Fut: Future<Output = TrailResult<T>> + Send + 'static,
    {
        let transition = DeviceTransition { device_id: device_id.clone(), operation, keeps_session };
        let runtime_stop = OwnedTask::spawn(runtime_transition(self.runtime.clone(), device_id.clone()));
        let occupants = self.occupants.of_device(device_id, keeps_session);
        let owners = join(
            join_all(occupants.iter().map(|occupant| occupant.end(SessionHoldReleaseReason::Invalidated))),
            join_all(self.features.iter().map(|feature| feature.release_device(&transition))),
        );
        let signals = async {
            if !keeps_session {
                // The daemon's observations hold Session leases through their signals; they end
                // here with every other long owner, or the slot would wait for them to drain.
                self.runtime.close_session_signals(device_id).await;
            }
        };
        join(owners, signals).await;
        for feature in &self.features {
            if let Err(error) = feature.settle_device(&transition).await {
                runtime_stop.cancel();
                runtime_stop.value().await;
                return Err(error);
            }
        }
        runtime_stop.value().await.unwrap_or_else(|| {
            Err(TrailError::new(TrailErrorCode::Cancelled, "The daemon operation was cancelled.")
                .detail("operation", operation))
        })
    }
}
