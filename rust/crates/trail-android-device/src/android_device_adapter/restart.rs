//! Rebooting a physical device and waiting for its next boot.

use std::path::Path;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandErrorKind, CommandRunner};
use trail_android::command_failure;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_device::{DeviceRestartResult, DeviceTransport};
use trail_logging::LogValue;

use super::live_state::ready_route;
use super::{AndroidDeviceAdapter, LOG, observation_of};
use crate::{
    AndroidDeviceDescriptorMapper, AndroidPhysicalDeviceObservation, AndroidPhysicalPresenceSnapshot,
    AndroidPhysicalPresenceUpdates,
};

impl AndroidDeviceAdapter {
    /// Reboots a physical Android device (`adb reboot`) after the Runtime has cleanly retired any
    /// active Session generation. Waits for a new `boot_id` over the presence and for
    /// `sys.boot_completed == 1`. Trail never unlocks a physical device: after the reboot it comes
    /// back locked and the next Session starts in the locked phase until the user unlocks it.
    pub(super) async fn restart(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return Err(Self::device_not_found(device_id));
        }
        let Some(setup) = &self.runner_setup else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Restarting a physical Android device requires adb.",
            )
            .detail("deviceId", device_id.as_str()));
        };
        self.presence.start();
        let snapshot = self.presence.settled(Self::DISCOVERY_SETTLE).await;
        let Some(observation) = observation_of(&snapshot.devices, device_id) else {
            return Err(Self::device_not_found(device_id));
        };
        let Some((route, previous_boot)) = ready_route(observation) else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The physical Android device is not ready to restart.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        };

        // Subscribed before the reboot is sent, so a fast reconnect is never missed.
        let updates = self.presence.updates();
        let mut command = AndroidCommand::new(&setup.adb_path, ["-s", route.adb_serial.as_str(), "reboot"]);
        command.output_limit_bytes = 16 * 1_024;
        let rebooted = self.command_runner.run(command, setup.reboot_timeout.min(Duration::from_secs(15))).await;
        let rebooted = match rebooted {
            Ok(rebooted) => Some(rebooted),
            // Over Wi-Fi the device can go down without closing the connection, and adb then waits
            // for an answer that never comes. Whether it rebooted is what the wait below proves.
            Err(error) if error.kind == CommandErrorKind::TimedOut => {
                LOG.debug(
                    "physical device reboot command got no answer; waiting for a new boot",
                    &[
                        ("device", LogValue::id(device_id.as_str())),
                        ("transport", LogValue::public(route.transport.as_str())),
                    ],
                );
                None
            }
            Err(error) => return Err(command_failure(&error, "android-device-reboot")),
        };
        if let Some(rebooted) = rebooted.filter(|rebooted| !rebooted.termination.succeeded()) {
            LOG.debug(
                "physical device reboot command failed",
                &[
                    ("device", LogValue::id(device_id.as_str())),
                    ("serial", LogValue::private(&route.adb_serial)),
                    ("termination", LogValue::private(format!("{:?}", rebooted.termination))),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device reboot command failed.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("serial", route.adb_serial.as_str()));
        }

        let deadline = monotonic_deadline(setup.reboot_timeout, self.clock.now());
        let returned = self.wait_for_new_boot(device_id, previous_boot, route.transport, updates, deadline).await?;
        let Some(returned_route) = returned.active_route() else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android device lost its adb route right after rebooting.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        };
        self.wait_for_boot_completed(
            &setup.adb_path,
            &returned_route.adb_serial,
            device_id,
            setup.boot_completed_poll_interval,
            deadline,
        )
        .await?;
        let device = AndroidDeviceDescriptorMapper::descriptor(&returned, None, self.clock.now())?;
        Ok(DeviceRestartResult { device, was_stopped: false })
    }

    async fn wait_for_new_boot(
        &self,
        device_id: &DeviceId,
        previous_boot: &str,
        previous_transport: DeviceTransport,
        mut updates: AndroidPhysicalPresenceUpdates,
        deadline: u64,
    ) -> TrailResult<AndroidPhysicalDeviceObservation> {
        let previous_boot = previous_boot.to_lowercase();
        let on_new_boot = |snapshot: &AndroidPhysicalPresenceSnapshot| {
            let candidate = observation_of(&snapshot.devices, device_id)?;
            let (_, boot_id) = ready_route(candidate)?;
            (boot_id.to_lowercase() != previous_boot).then(|| candidate.clone())
        };
        if let Some(returned) = on_new_boot(&self.presence.current()) {
            return Ok(returned);
        }
        let pushed = async {
            while let Some(snapshot) = updates.next().await {
                if let Some(returned) = on_new_boot(&snapshot) {
                    return Some(returned);
                }
            }
            None
        };
        let found = tokio::select! {
            found = pushed => found,
            () = self.clock.sleep_until(deadline) => None,
        };
        found.ok_or_else(|| {
            // Some devices keep adb off after a reboot until the first unlock (USB data, and
            // wireless debugging that must be turned on again); Trail never unlocks.
            let hint = if previous_transport == DeviceTransport::Network {
                "Wireless debugging may remain off until the device is unlocked and it is re-enabled on the device."
            } else {
                "Some devices keep USB debugging off until the first unlock after a reboot: unlock the device."
            };
            TrailError::new(
                TrailErrorCode::Timeout,
                format!("The Android device did not finish rebooting before the deadline. {hint}"),
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("transport", previous_transport.as_str())
        })
    }

    async fn wait_for_boot_completed(
        &self,
        adb_path: &Path,
        serial: &str,
        device_id: &DeviceId,
        poll_interval: Duration,
        deadline: u64,
    ) -> TrailResult<()> {
        loop {
            let now = self.clock.now();
            if now >= deadline {
                return Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    "The Android device reconnected over adb, but did not finish booting before the deadline.",
                )
                .retryable(true)
                .detail("deviceId", device_id.as_str())
                .detail("serial", serial));
            }
            let remaining = Duration::from_nanos(deadline - now);
            let mut command = AndroidCommand::new(adb_path, ["-s", serial, "shell", "getprop", "sys.boot_completed"]);
            command.output_limit_bytes = 4 * 1_024;
            match self.command_runner.run(command, remaining.min(Duration::from_secs(5))).await {
                Ok(result) if result.termination.succeeded() && result.standard_output.trim() == "1" => return Ok(()),
                Ok(_) => {}
                Err(error) => LOG.debug(
                    "android_device_boot_completed_probe_failed",
                    &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::private(error))],
                ),
            }
            self.clock.sleep_until(deadline.min(monotonic_deadline(poll_interval, self.clock.now()))).await;
        }
    }
}
