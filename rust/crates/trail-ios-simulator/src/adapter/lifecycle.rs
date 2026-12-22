use std::time::Duration;

use trail_base::{DeviceId, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_device::{DeviceDeleteResult, DeviceDescriptor, DeviceObservedState, DeviceStartResult, DeviceStopResult};
use trail_ios_stream::IosSimulatorDisplayObservation;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::{IosSimulatorAdapter, device_error};

impl IosSimulatorAdapter {
    /// Starts the Simulator and proves it usable: a started device whose guest has no display is
    /// restarted once, also when it was already booted. A device booted elsewhere reads `Started`
    /// before its guest finished booting, so an already started device also waits for boot
    /// completion (~0.6 s when it is long done).
    pub(super) async fn start(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        let initial = self.resolve(device_id).await?;
        let already_started = match initial.observed_state {
            DeviceObservedState::Started => true,
            DeviceObservedState::Stopped | DeviceObservedState::Transitioning => false,
            DeviceObservedState::Unavailable | DeviceObservedState::Unknown => {
                return Err(device_error(
                    TrailErrorCode::DeviceNotReady,
                    "The iOS Simulator cannot be started from its current state.",
                    device_id,
                ));
            }
        };
        let boot_first = initial.observed_state == DeviceObservedState::Stopped;
        let device = self.boot_and_await_readiness(device_id, boot_first, &initial.runtime).await?;
        if self.display_is_absent(device_id).await {
            let device = self.restart_for_missing_display(device_id, &initial.runtime).await?;
            return Ok(DeviceStartResult { device, already_started: false });
        }
        if already_started {
            // The guest is already up, so there is no pre-boot window: its jobs are unloaded in
            // place and nothing is written to the device.
            self.slim_service.slim_running_device(device_id.native_identifier(), &initial.runtime).await;
        }
        Ok(DeviceStartResult { device, already_started })
    }

    async fn boot_and_await_readiness(
        &self,
        device_id: &DeviceId,
        boot_first: bool,
        runtime: &str,
    ) -> TrailResult<DeviceDescriptor> {
        let udid = device_id.native_identifier();
        let mut slim_plan = None;
        if boot_first {
            // This window (device down, boot not yet asked for) is the only one where SpringBoard's
            // layout can be edited; a change there only ever exists because the person asked for it.
            self.slim_service.apply_pending_home_layout_change(udid);
            // The override store is only read when launchd_sim starts, so this is also the one
            // chance to boot slim.
            slim_plan = self.slim_service.prepare_slim_boot(udid, runtime).await;
            self.boot(device_id).await?;
        }

        let command = self.simctl(["bootstatus", udid, "-b"]);
        let readiness = self.command_executor.run(command, self.configuration.boot_timeout).await?;
        if !readiness.termination.succeeded() {
            return Err(device_error(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator did not become ready after start.",
                device_id,
            ));
        }
        let started = self.resolve(device_id).await?;
        if started.observed_state != DeviceObservedState::Started {
            return Err(device_error(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator start completed without a started observation.",
                device_id,
            ));
        }
        if let Some(plan) = slim_plan {
            // Reconcile before the undo: once the disabled bits are cleared, the guest's own view
            // no longer shows what this boot honored.
            self.slim_service.complete_slim_boot(&plan).await;
        }
        Ok(started)
    }

    async fn boot(&self, device_id: &DeviceId) -> TrailResult<()> {
        // Booting is as slow as readiness on a loaded host; a shorter deadline kills `simctl` while
        // CoreSimulator keeps booting the device unobserved.
        let command = self.simctl(["boot", device_id.native_identifier()]);
        let boot = self.command_executor.run(command, self.configuration.boot_timeout).await?;
        if boot.termination.succeeded() || self.resolve(device_id).await?.observed_state == DeviceObservedState::Started
        {
            return Ok(());
        }
        // simctl says why on stderr ("Unable to boot…"); without it the failure has no cause.
        LOG.notice(
            "simctl boot failed",
            &[
                ("device", LogValue::id(device_id)),
                ("termination", LogValue::private(boot.termination)),
                ("stderr", LogValue::private(boot.standard_error)),
            ],
        );
        Err(device_error(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator could not be started.",
            device_id,
        ))
    }

    /// The only heal for a guest booted without its display. One attempt; a second missing display
    /// is terminal for this start and carries no restart recovery, so nothing loops.
    async fn restart_for_missing_display(&self, device_id: &DeviceId, runtime: &str) -> TrailResult<DeviceDescriptor> {
        LOG.notice("Restarting iOS Simulator booted without display", &[("device", LogValue::id(device_id))]);
        self.stop(device_id).await?;
        let restarted = self.boot_and_await_readiness(device_id, true, runtime).await?;
        if !self.display_is_absent(device_id).await {
            return Ok(restarted);
        }
        Err(device_error(
            TrailErrorCode::DeviceNotReady,
            "The iOS Simulator booted without its display again after a restart.",
            device_id,
        )
        .detail("cause", Self::DISPLAY_UNAVAILABLE))
    }

    /// True only on proof: the probe saw the booted device without a display for the whole grace
    /// window. An inconclusive probe never triggers a restart. The wait stays on a timer: attach is
    /// framebuffer state in SimulatorKit, not in `device.plist`, so the device-set watcher has no
    /// event for it.
    pub(super) async fn display_is_absent(&self, device_id: &DeviceId) -> bool {
        let deadline = monotonic_deadline(self.configuration.display_grace, self.clock.now());
        loop {
            match self.display_probe.observe(device_id.native_identifier()).await {
                IosSimulatorDisplayObservation::Attached => return false,
                IosSimulatorDisplayObservation::Inconclusive(reason) => {
                    LOG.debug(
                        "Display probe inconclusive",
                        &[("device", LogValue::id(device_id)), ("reason", LogValue::private(reason))],
                    );
                    return false;
                }
                IosSimulatorDisplayObservation::Absent => {
                    if self.clock.now() >= deadline {
                        return true;
                    }
                    tokio::time::sleep(self.configuration.display_poll_interval).await;
                }
            }
        }
    }

    pub(super) async fn stop(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let initial = self.resolve(device_id).await?;
        match initial.observed_state {
            DeviceObservedState::Stopped => {
                return Ok(DeviceStopResult { device: initial, already_stopped: true });
            }
            DeviceObservedState::Started | DeviceObservedState::Transitioning => {}
            DeviceObservedState::Unavailable | DeviceObservedState::Unknown => {
                return Err(device_error(
                    TrailErrorCode::DeviceNotReady,
                    "The iOS Simulator cannot be stopped from its current state.",
                    device_id,
                ));
            }
        }

        // Open before the shutdown so the state change it causes cannot slip between the command
        // and the first wait. The signal only says "something changed": the loop re-reads.
        let mut changes = (self.state_changes)();
        let command = self.simctl(["shutdown", device_id.native_identifier()]);
        let shutdown = self.command_executor.run(command, self.configuration.stop_timeout).await?;
        if !shutdown.termination.succeeded() {
            let device = self.resolve(device_id).await?;
            if device.observed_state == DeviceObservedState::Stopped {
                return Ok(DeviceStopResult { device, already_stopped: false });
            }
            return Err(device_error(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator shutdown command failed.",
                device_id,
            ));
        }

        let deadline = monotonic_deadline(self.configuration.stop_timeout, self.clock.now());
        while self.clock.now() < deadline {
            let device = self.resolve(device_id).await?;
            if device.observed_state == DeviceObservedState::Stopped {
                return Ok(DeviceStopResult { device, already_stopped: false });
            }
            // Wake on the device set changing; the interval is only the safety net.
            wait_for_change(&mut changes, self.configuration.stop_poll_interval).await;
        }
        Err(device_error(
            TrailErrorCode::Timeout,
            "The iOS Simulator did not stop before the shutdown deadline.",
            device_id,
        ))
    }

    /// Deletes the simulator with `simctl delete`. It must be shut down first (the Runtime stops it
    /// before calling here); a device still on is refused instead of being stopped silently.
    pub(super) async fn delete(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        if self.resolve(device_id).await?.observed_state != DeviceObservedState::Stopped {
            return Err(device_error(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator must be shut down before it is deleted.",
                device_id,
            ));
        }
        let command = self.simctl(["delete", device_id.native_identifier()]);
        let deletion = self.command_executor.run(command, self.configuration.stop_timeout).await?;
        if self.discover().await?.iter().any(|device| device.device_id == *device_id) {
            let message = if deletion.termination.succeeded() {
                "The iOS Simulator is still listed after it was deleted."
            } else {
                "The iOS Simulator delete command failed."
            };
            return Err(device_error(TrailErrorCode::HostTransportUnavailable, message, device_id));
        }
        Ok(DeviceDeleteResult { device_id: device_id.clone(), was_running: false })
    }
}

/// Returns on the next change or after `limit`, whichever is first. A stream that ended leaves the
/// limit as the beat.
async fn wait_for_change(changes: &mut trail_base::EventStream<()>, limit: Duration) {
    let change = async {
        if changes.next().await.is_none() {
            std::future::pending::<()>().await;
        }
    };
    // Running out of time is the expected end of a quiet wait.
    let _elapsed = tokio::time::timeout(limit, change).await;
}
