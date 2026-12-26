//! Use over Wi-Fi: the switches turned on through the cable, on plug when the user asked for it or
//! on explicit request.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceTransport, PhysicalDeviceDiagnostic, PhysicalDevicePairingDiagnostic, PhysicalDeviceWirelessUsing,
};
use trail_ios_device_link::{IosLockdownFailure, IosPresentDevice, IosWirelessEnabling};
use trail_logging::LogValue;

use super::{IosDeviceAdapter, LOG, locked};

/// Why the switches were not turned on.
type Refusal = IosLockdownFailure;

fn wireless_error(message: &str, diagnostic: &str, device_id: &DeviceId, retryable: bool) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, message)
        .retryable(retryable)
        .detail("deviceId", device_id.as_str())
        .detail("diagnostic", diagnostic)
        .detail("reason", diagnostic)
}

fn needs_cable(device_id: &DeviceId) -> TrailError {
    wireless_error(
        "Use over Wi\u{2011}Fi starts from a USB cable: plug the phone in.",
        PhysicalDevicePairingDiagnostic::WirelessNeedsCable.as_str(),
        device_id,
        false,
    )
}

fn refusal_error(failure: &Refusal, device_id: &DeviceId) -> TrailError {
    match failure {
        IosLockdownFailure::Untrusted(_) => wireless_error(
            "The physical device does not trust this computer. Ask the user to unlock it and tap Trust, then retry.",
            PhysicalDeviceDiagnostic::DeviceUntrusted.as_str(),
            device_id,
            true,
        ),
        IosLockdownFailure::Locked(_) => wireless_error(
            "The physical device is locked. Ask the user to unlock it, then retry. Trail never unlocks a device.",
            PhysicalDeviceDiagnostic::RequiresUnlock.as_str(),
            device_id,
            true,
        ),
        // The cable went away while asking.
        IosLockdownFailure::NotFound(_) => needs_cable(device_id),
        // No diagnostic of its own: the client says something went wrong and offers a retry.
        IosLockdownFailure::Other(_) => TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The physical device did not turn its Wi\u{2011}Fi on. Retry; if it keeps failing, reconnect the device.",
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str()),
    }
}

impl IosDeviceAdapter {
    pub(super) fn enable_wireless_once(&self, device: &IosPresentDevice) {
        // Off: the plug is not marked handled, so turning the setting on applies to it.
        let Some(wireless) = self.parts.wireless.clone() else { return };
        if !self.parts.wireless_on_plug.is_enabled() || !device.transports.contains(&DeviceTransport::Usb) {
            return;
        }
        // A device this daemon does not own is not touched nor marked handled: it is applied once
        // when it becomes owned.
        let device_id = match DeviceId::new(DeviceNamespace::IosDevice, device.udid.clone()) {
            Ok(device_id) => device_id,
            Err(error) => {
                LOG.debug(
                    "Wi-Fi on plug skipped: device id invalid",
                    &[
                        ("device", LogValue::id(&device.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                return;
            }
        };
        // Already reachable over Wi-Fi: nothing to turn on, and the plug counts as handled
        // whoever uses the device, so a switch the user turns off by hand stays off.
        if device.transports.contains(&DeviceTransport::Network) {
            locked(&self.wireless_handled).insert(device.udid.clone(), device.attach_generation);
            return;
        }
        if !self.parts.wireless_on_plug.may_change(&device_id) {
            LOG.debug("Wi-Fi on plug skipped: device not in use here", &[("device", LogValue::id(&device.udid))]);
            return;
        }
        if !self.mark_wireless_handled(&device.udid, device.attach_generation) {
            return;
        }
        let (udid, generation) = (device.udid.clone(), device.attach_generation);
        let adapter = self.this.clone();
        tokio::spawn(async move {
            let Some(adapter) = adapter.upgrade() else { return };
            if let Err(error) = adapter.switch_wireless_on(&wireless, &udid, generation).await {
                LOG.debug(
                    "physical device Wi-Fi could not be turned on",
                    &[
                        ("device", LogValue::id(&udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
            }
        });
    }

    /// `false` when this plug was handled already.
    fn mark_wireless_handled(&self, udid: &str, generation: u64) -> bool {
        locked(&self.wireless_handled).insert(udid.to_owned(), generation) != Some(generation)
    }

    fn unmark_wireless_handled(&self, udid: &str, generation: u64) {
        let mut handled = locked(&self.wireless_handled);
        if handled.get(udid) == Some(&generation) {
            handled.remove(udid);
        }
    }

    async fn switch_wireless_on(
        &self,
        wireless: &Arc<dyn IosWirelessEnabling>,
        udid: &str,
        generation: u64,
    ) -> Result<(), Refusal> {
        // Only ever through the cable.
        let switches = wireless.enable_wireless(udid, DeviceTransport::Usb).await?;
        // Set up now, by Trail's own write (or already on): the descriptor says so without
        // another read.
        let changed = locked(&self.wireless_turned_on).insert(udid.to_owned(), generation) != Some(generation);
        if changed {
            self.session_changes.signal();
        }
        if switches.enabled.is_empty() {
            LOG.debug("physical device Wi-Fi already on", &[("device", LogValue::id(udid))]);
        } else {
            LOG.info(
                "physical device Wi-Fi turned on through the cable",
                &[
                    ("device", LogValue::id(udid)),
                    ("switches", LogValue::private(switches.enabled.join(","))),
                    ("count", LogValue::public(switches.enabled.len())),
                ],
            );
        }
        Ok(())
    }

    pub(super) fn apply_wireless_to_plugged_devices(&self, reset_handled: bool) {
        if reset_handled {
            locked(&self.wireless_handled).clear();
        }
        let Some(known) = self.parts.presence.known_devices() else {
            LOG.debug("Wi-Fi on plug turned on before the presence had a snapshot; the next plug applies", &[]);
            return;
        };
        for device in known.iter().filter(|device| device.transports.contains(&DeviceTransport::Usb)) {
            // A device without a good lockdown answer yet is applied when discovery reads it.
            let trusted = locked(&self.cache)
                .get(&device.udid)
                .is_some_and(|entry| entry.attach_generation == device.attach_generation && !entry.is_failure);
            if trusted {
                self.enable_wireless_once(device);
            }
        }
    }
}

#[async_trait]
impl PhysicalDeviceWirelessUsing for IosDeviceAdapter {
    async fn use_wireless_connection(&self, device_id: &DeviceId) -> TrailResult<()> {
        if device_id.namespace() != DeviceNamespace::IosDevice {
            return Err(Self::not_found(device_id));
        }
        let Some(wireless) = &self.parts.wireless else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail cannot turn on the Wi-Fi of an iPhone without its device library.",
            )
            .detail("capability", "wirelessSwitches"));
        };
        let udid = device_id.native_identifier();
        let present = self.parts.presence.current_devices().await.map_err(|error| {
            LOG.debug(
                "Use over Wi-Fi: usbmuxd unreachable",
                &[
                    ("device", LogValue::id(udid)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            wireless_error(
                "The physical device could not be reached. Check the cable, then retry.",
                PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
                device_id,
                true,
            )
        })?;
        let Some(device) = present.into_iter().find(|device| device.udid == udid) else {
            return Err(Self::not_found(device_id));
        };
        // Already reachable over Wi-Fi: nothing to turn on, and the plug counts as handled.
        if device.transports.contains(&DeviceTransport::Network) {
            self.mark_wireless_handled(udid, device.attach_generation);
            return Ok(());
        }
        if !device.transports.contains(&DeviceTransport::Usb) {
            return Err(needs_cable(device_id));
        }
        self.mark_wireless_handled(udid, device.attach_generation);
        self.switch_wireless_on(wireless, udid, device.attach_generation).await.map_err(|failure| {
            // Not turned on: the plug is not handled, so the policy (or another request) may
            // still try.
            self.unmark_wireless_handled(udid, device.attach_generation);
            LOG.debug(
                "Use over Wi-Fi refused by the device",
                &[("device", LogValue::id(udid)), ("failure", LogValue::private(&failure))],
            );
            refusal_error(&failure, device_id)
        })
    }
}
