//! Physical restart runs after the tunnel has been retired. Diagnostics Relay acknowledges
//! the request before the phone shuts down, so its reply alone cannot complete the operation.

use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceObservedState, DeviceRestartResult};
use trail_ios_device_link::{IosDeviceDescriptorMapper, IosDeviceRestarting, IosLockdownOutcome, IosPresentDevice};
use trail_logging::LogValue;

use super::{IosDeviceAdapter, LOG, locked};

impl IosDeviceAdapter {
    pub(super) fn restarter(&self, id: &DeviceId) -> TrailResult<&dyn IosDeviceRestarting> {
        if id.namespace() != DeviceNamespace::IosDevice {
            return Err(Self::not_found(id));
        }
        self.parts.restarter.as_deref().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The iPhone restart service is unavailable.")
                .detail("deviceId", id.as_str())
        })
    }

    pub(super) async fn present_phone(&self, id: &DeviceId) -> TrailResult<Option<IosPresentDevice>> {
        Ok(self.parts.presence.current_devices().await?.into_iter().find(|p| p.udid == id.native_identifier()))
    }

    pub(super) async fn restart(&self, id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        let relay = self.restarter(id)?;
        let mut changes = self.parts.presence.changes();
        let before = self.present_phone(id).await?.ok_or_else(|| Self::not_found(id))?;
        let previous = self.outcome(&before).await;
        let descriptor =
            IosDeviceDescriptorMapper::descriptor(&before, &previous, None, false, false, self.parts.clock.now())?;
        if descriptor.observed_state != DeviceObservedState::Started {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The iPhone is not ready to restart.")
                .detail("deviceId", id.as_str()));
        }
        relay.restart(&before.udid, before.active_transport()).await.map_err(|failure| {
            LOG.debug(
                "iPhone restart request failed",
                &[("device", LogValue::id(&before.udid)), ("failure", LogValue::private(&failure))],
            );
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "The iPhone did not confirm the restart request.")
                .detail("deviceId", id.as_str())
        })?;

        // Unlocking after boot does not always produce another presence event. Refresh lockdown
        // while attached, but never send a second restart, even if the cable drops.
        let returned = async {
            loop {
                let attached = self.present_phone(id).await?;
                if let Some(phone) = &attached {
                    locked(&self.cache).remove(&phone.udid);
                    let current = self.outcome(phone).await;
                    if new_boot(&previous, &current, before.attach_generation != phone.attach_generation) {
                        let device = IosDeviceDescriptorMapper::descriptor(
                            phone,
                            &current,
                            None,
                            false,
                            false,
                            self.parts.clock.now(),
                        )?;
                        if device.observed_state == DeviceObservedState::Started {
                            self.session_changes.signal();
                            return Ok(DeviceRestartResult { device, was_stopped: false });
                        }
                    }
                }
                tokio::select! {
                    changed = changes.next() => {
                        if changed.is_none() {
                            return Err(Self::not_found(id));
                        }
                    }
                    () = tokio::time::sleep(Duration::from_secs(2)), if attached.is_some() => {}
                }
            }
        };
        tokio::time::timeout(Duration::from_secs(150), returned).await.map_err(|_| {
            TrailError::new(
                TrailErrorCode::Timeout,
                "The iPhone did not return after restarting. Check its connection and unlock it.",
            )
            .detail("deviceId", id.as_str())
        })?
    }
}

fn new_boot(before: &IosLockdownOutcome, after: &IosLockdownOutcome, reattached: bool) -> bool {
    let (IosLockdownOutcome::Values(old), IosLockdownOutcome::Values(new)) = (before, after) else {
        return false;
    };
    match old.boot_session_id.as_deref().filter(|id| !id.is_empty()) {
        Some(id) => {
            new.boot_session_id.as_deref().is_some_and(|next| !next.is_empty() && !id.eq_ignore_ascii_case(next))
        }
        None => reattached,
    }
}
