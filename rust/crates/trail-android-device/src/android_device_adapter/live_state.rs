//! What the adapter answers from memory: the presence and the route each generation rides on.

use std::time::Duration;

use trail_android::AndroidRunningInstance;
use trail_android::adb::AdbConnectionState;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceObservedState, DeviceTransport, DiagnosticField, PhysicalDeviceDiagnostic, SafeDiagnostic};

use super::{AndroidDeviceAdapter, locked, observation_of};
use crate::android_physical_device_inventory::describe;
use crate::{
    AndroidDeviceDescriptorMapper, AndroidPhysicalDeviceObservation, AndroidPhysicalPresenceSnapshot,
    AndroidPhysicalRoute,
};

/// The boot a usable observation was identified on.
fn boot_identity(observation: &AndroidPhysicalDeviceObservation) -> Option<&str> {
    observation.identity.as_ref()?.boot_id.as_deref().filter(|boot_id| !boot_id.is_empty())
}

/// The usable route and the boot of a device ready for adb commands.
pub(super) fn ready_route(observation: &AndroidPhysicalDeviceObservation) -> Option<(&AndroidPhysicalRoute, &str)> {
    if AndroidDeviceDescriptorMapper::unusable_diagnostic(observation).is_some() {
        return None;
    }
    Some((observation.active_route()?, boot_identity(observation)?))
}

fn is_same_transport(route: &AndroidPhysicalRoute, other: &AndroidPhysicalRoute) -> bool {
    route.adb_serial == other.adb_serial && route.transport_id == other.transport_id
}

impl AndroidDeviceAdapter {
    /// How long an operation that failed waits for adb's push before deciding its route is still
    /// there: the Runner's socket closes with the cable, the device list follows a moment later.
    const ROUTE_LOSS_SETTLE: Duration = Duration::from_millis(500);

    pub(super) fn live_route(&self, device_id: &DeviceId) -> Option<AndroidPhysicalRoute> {
        locked(&self.live_routes).get(device_id).cloned()
    }

    /// The route a new generation rides on; the Session's teardown unbinds it.
    pub fn bind_generation(&self, device_id: &DeviceId, route: AndroidPhysicalRoute) {
        locked(&self.live_routes).insert(device_id.clone(), route);
    }

    pub fn unbind_generation(&self, device_id: &DeviceId) {
        locked(&self.live_routes).remove(device_id);
    }

    pub(super) fn power_state_now(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return None;
        }
        let devices = self.presence.current().devices;
        Some(Self::power_state(observation_of(&devices, device_id), self.live_route(device_id).as_ref()))
    }

    /// From memory: the live generation rides Wi-Fi while a usable USB route of the same boot is
    /// present (always cable priority).
    pub(super) fn preferred_route_available_now(&self, device_id: &DeviceId) -> bool {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return false;
        }
        let Some(live_route) = self.live_route(device_id) else { return false };
        let Some(token) = self.state.token(device_id) else { return false };
        let devices = self.presence.current().devices;
        Self::preferred_route_available(
            observation_of(&devices, device_id),
            Some(&live_route),
            token.boot_identity.as_str(),
        )
    }

    /// Why the device reads `Unavailable` (`power_state`): `None` when it is disconnected (its
    /// generation's transport is gone), else what keeps the connected device from being used.
    pub(super) fn unavailability_now(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return None;
        }
        let devices = self.presence.current().devices;
        Self::unavailability(observation_of(&devices, device_id), self.live_route(device_id).as_ref())
    }

    /// True iff `live_route` is a network route and the observation, identity read on
    /// `boot_identity`, has a usable USB route.
    pub(super) fn preferred_route_available(
        observation: Option<&AndroidPhysicalDeviceObservation>,
        live_route: Option<&AndroidPhysicalRoute>,
        boot_identity: &str,
    ) -> bool {
        let (Some(observation), Some(live_route)) = (observation, live_route) else { return false };
        let boot_id = observation.identity.as_ref().and_then(|identity| identity.boot_id.as_deref());
        live_route.transport == DeviceTransport::Network
            && AndroidDeviceDescriptorMapper::unusable_diagnostic(observation).is_none()
            && boot_id == Some(boot_identity)
            && observation
                .routes
                .iter()
                .any(|route| route.transport == DeviceTransport::Usb && route.state == AdbConnectionState::Device)
    }

    pub(super) fn unavailability(
        observation: Option<&AndroidPhysicalDeviceObservation>,
        live_route: Option<&AndroidPhysicalRoute>,
    ) -> Option<SafeDiagnostic> {
        let observation = observation?;
        let Some(live_route) = live_route else {
            return AndroidDeviceDescriptorMapper::unusable_diagnostic(observation);
        };
        // The generation's own transport, still listed but not usable (authorization revoked).
        let listed = observation.routes.iter().find(|route| is_same_transport(route, live_route))?;
        match listed.state {
            AdbConnectionState::Unauthorized
            | AdbConnectionState::Authorizing
            | AdbConnectionState::NoPermissions(_) => Some(
                PhysicalDeviceDiagnostic::DeviceUntrusted
                    .diagnostic_with_fields(vec![DiagnosticField::new("adbState", describe(&listed.state))]),
            ),
            _ => None,
        }
    }

    /// With a live generation, the answer is for its route: that transport gone or no longer usable
    /// is `Unavailable`, so the Runtime's power watch ends the Session even when another route (the
    /// cable plugged in under a Wi‑Fi Session) is up; the next lease opens a new generation on what
    /// remains. Without one, the descriptor's rule decides (a usable route and a supported Android
    /// is `Started`).
    pub(super) fn power_state(
        observation: Option<&AndroidPhysicalDeviceObservation>,
        live_route: Option<&AndroidPhysicalRoute>,
    ) -> DeviceObservedState {
        let usable = observation.is_some_and(|observation| match live_route {
            Some(live_route) => observation
                .routes
                .iter()
                .any(|route| is_same_transport(route, live_route) && route.state == AdbConnectionState::Device),
            None => AndroidDeviceDescriptorMapper::unusable_diagnostic(observation).is_none(),
        });
        if usable { DeviceObservedState::Started } else { DeviceObservedState::Unavailable }
    }

    /// Whether `route` (a generation's) is gone from the presence, waiting briefly for adb's push.
    pub(super) async fn generation_route_lost(&self, device_id: &DeviceId, route: &AndroidPhysicalRoute) -> bool {
        let lost = |snapshot: &AndroidPhysicalPresenceSnapshot| {
            let observation = observation_of(&snapshot.devices, device_id);
            Self::power_state(observation, Some(route)) != DeviceObservedState::Started
        };
        if lost(&self.presence.current()) {
            return true;
        }
        let mut updates = self.presence.updates();
        let pushed = async {
            while let Some(snapshot) = updates.next().await {
                if lost(&snapshot) {
                    return true;
                }
            }
            false
        };
        // A route still there after the wait is a route that was not lost.
        tokio::time::timeout(Self::ROUTE_LOSS_SETTLE, pushed).await.unwrap_or(false)
    }

    /// The usable route of a present device on the boot the Session was planned for.
    pub(super) fn usable_route(&self, device_id: &DeviceId, boot_identity: &str) -> Option<AndroidPhysicalRoute> {
        let devices = self.presence.current().devices;
        let observation = observation_of(&devices, device_id)?;
        if AndroidDeviceDescriptorMapper::unusable_diagnostic(observation).is_some()
            || observation.identity.as_ref()?.boot_id.as_deref() != Some(boot_identity)
        {
            return None;
        }
        observation.active_route().cloned()
    }

    /// Resolves the live adb route and boot identity for a physical Android device from in-memory
    /// presence (used by consumers outside a Session, such as crash evidence and recovery).
    pub async fn resolve_active_instance(
        &self,
        device_id: &DeviceId,
        expected_boot_identity: Option<&str>,
    ) -> TrailResult<AndroidRunningInstance> {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "The device does not belong to the physical Android adapter.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        self.presence.start();
        let snapshot = self.presence.settled(Self::DISCOVERY_SETTLE).await;
        let Some(observation) = observation_of(&snapshot.devices, device_id) else {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "The physical Android device was not found.")
                .detail("deviceId", device_id.as_str()));
        };
        let Some((route, boot_id)) = ready_route(observation) else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The physical Android device is not ready for adb commands.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        };
        if let Some(expected) = expected_boot_identity.map(str::to_lowercase)
            && boot_id.to_lowercase() != expected
        {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The physical Android device boot identity changed.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("expectedBootIdentity", expected)
            .detail("actualBootIdentity", boot_id.to_lowercase()));
        }
        Ok(AndroidRunningInstance::new(device_id.clone(), &route.adb_serial, boot_id))
    }

    /// All currently usable physical Android instances from in-memory presence, for the restoration
    /// of physical device state at startup and shutdown.
    pub async fn active_instances(&self) -> Vec<AndroidRunningInstance> {
        self.presence.start();
        let snapshot = self.presence.settled(Self::DISCOVERY_SETTLE).await;
        let instance = |observation: &AndroidPhysicalDeviceObservation| {
            let (route, boot_id) = ready_route(observation)?;
            Some(AndroidRunningInstance::new(observation.device_id.clone(), &route.adb_serial, boot_id))
        };
        snapshot.devices.iter().filter_map(instance).collect()
    }
}
