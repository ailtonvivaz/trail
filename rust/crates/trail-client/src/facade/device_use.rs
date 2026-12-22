//! Using a physical device on demand and the daemon-wide physical device settings. Host-level: none
//! of these takes a Session lease of the caller; the daemon holds the device.

use futures_util::StreamExt as _;
use futures_util::stream::BoxStream;
use trail_api as api;
use trail_client_models::{
    DeviceUsageState, DeviceUseReceipt, DeviceUseReleaseReceipt, PhysicalDeviceConnectionResult,
    PhysicalDevicePreferences,
};

use super::{mapped, send};
use crate::{
    TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult, TrailObservationTopic, TrailObserved,
};

impl TrailClient {
    /// The daemon-wide settings of physical devices.
    pub async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        Ok(send!(self, get_physical_device_preferences).into())
    }

    /// Changes the settings and returns them as they are now.
    pub async fn set_physical_device_preferences(
        &self,
        preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        Ok(send!(self, set_physical_device_preferences, api::PhysicalDevicePreferencesChangeRequest::from(preferences))
            .into())
    }

    /// The settings now, then every change, until the caller drops the stream.
    pub fn observe_physical_device_preferences(
        &self,
    ) -> BoxStream<'static, TrailClientResult<PhysicalDevicePreferences>> {
        self.observe(TrailObservationTopic::physical_device_preferences())
            .filter_map(|element| async move {
                match element {
                    Ok(TrailObserved::Value { value, .. } | TrailObserved::Event { value, .. }) => {
                        Some(Ok(value.into()))
                    }
                    // A stale or current mark carries no new value.
                    Ok(_) => None,
                    Err(error) => Some(Err(error)),
                }
            })
            .boxed()
    }

    /// Asks the daemon to use a connected physical device and keep using it, reconnecting it when
    /// the cable or network drops. Returns once the use is `inUse` or `failed`; at the daemon's
    /// deadline it fails `device_not_ready` (`reason=use_pending`) and the request stays. A virtual
    /// device is refused; another Trail's device fails `device_in_use`.
    pub async fn use_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReceipt> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, use_device, api::DeviceUseRequest { device_id: device_id.to_owned() }))
    }

    /// Stops using a device: the Session the daemon holds ends, and every other lease on it ends
    /// with `device_not_ready` (`reason=use_stopped`). `released` is false when no request stood.
    pub async fn release_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        self.validate_operation_identity(device_id)?;
        Ok(send!(self, release_device, api::DeviceUseReleaseRequest { device_id: device_id.to_owned() }).into())
    }

    /// "Use over Wi-Fi": for a device on a USB cable, turns wireless debugging on through the cable
    /// and waits for its network route. The setting stays on.
    pub async fn use_device_over_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, use_device_over_wifi, api::DeviceWifiConnectionRequest { device_id: device_id.to_owned() }))
    }

    /// Restarts the adb server the Android devices connect through. Every program that talks to
    /// that server loses its connection for about a second, so callers ask the person first.
    pub async fn restart_adb_server(&self) -> TrailClientResult<()> {
        send!(self, restart_adb_server);
        Ok(())
    }
}

/// The error a caller reports when the use settled as `failed`: the daemon's failure code (else
/// `device_not_ready`) and its reason when it named one, not retryable by repeating the call.
pub fn device_use_failure(receipt: &DeviceUseReceipt) -> Option<TrailClientError> {
    let usage = &receipt.usage;
    if usage.state != DeviceUsageState::Failed {
        return None;
    }
    let code = usage
        .failure_code
        .as_deref()
        .and_then(TrailClientErrorCode::from_raw)
        .unwrap_or(TrailClientErrorCode::DeviceNotReady);
    let error =
        TrailClientError::new(code, "Trail could not open the device; it keeps the request until it is released.")
            .correlation_id(receipt.metadata.correlation_id.clone())
            .detail("deviceId", receipt.device_id.clone())
            .detail("reason", "use_failed");
    Some(match &usage.failure_reason {
        Some(reason) => error.detail("failureReason", reason.clone()),
        None => error,
    })
}
