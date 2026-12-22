//! The state a surface shows for a device.

use trail_base::DeviceEnvironment;
use trail_runtime::{DeviceUsage, DeviceUsageState};

use crate::{DeviceDescriptor, DeviceObservedState, DevicePresence, PhysicalDeviceDiagnostic};

string_enum! {
    /// Derived once here from the device's axes (observed state, presence, diagnostic, holder, use).
    /// The daemon sends it ready in the catalog and no client recomputes it.
    pub enum DeviceDisplayState {
        /// A virtual device that is booting.
        Starting = "starting",
        /// A virtual device that is shutting down.
        Stopping = "stopping",
        /// A virtual device that is shut down.
        Off = "off",
        /// A remembered physical device the host does not reach right now.
        Disconnected = "disconnected",
        /// Another Trail on this host holds the device.
        InUseByOtherTrail = "inUseByOtherTrail",
        /// A connected physical device that carries a diagnostic (untrusted, locked, Developer Mode
        /// off…).
        NeedsAttention = "needsAttention",
        /// A connected physical device, free to use.
        Connected = "connected",
        /// A running virtual device, free.
        On = "on",
        /// The user asked to use the device and its Session is opening.
        Opening = "opening",
        /// The user asked to use the device and its Session is ready.
        InUse = "inUse",
        /// The user asked to use the device and Trail is getting its Session back (network dropped
        /// while on Wi-Fi, a Session lost while the device stays connected). A device last on the
        /// cable alone that goes away is `Disconnected`.
        Reconnecting = "reconnecting",
        /// The user asked to use the device and its Session cannot open
        /// (`DeviceUsage.failure_code`).
        Failed = "failed",
    }
}

impl DeviceDisplayState {
    /// First rule that holds wins, in the order of the precedence table.
    ///
    /// `is_stopping` tells a transitioning virtual device that is going down from one that is coming
    /// up; the descriptor itself only knows it is `Transitioning`. `usage` is the device's use axis;
    /// `None` reads as free.
    pub fn derive(
        device: &DeviceDescriptor,
        held_by_another_trail: bool,
        is_stopping: bool,
        usage: Option<&DeviceUsage>,
    ) -> Self {
        let physical = device.environment == DeviceEnvironment::Physical;
        if !physical {
            match device.observed_state {
                DeviceObservedState::Transitioning => {
                    return if is_stopping {
                        Self::Stopping
                    } else {
                        Self::Starting
                    };
                }
                DeviceObservedState::Stopped => return Self::Off,
                DeviceObservedState::Started
                | DeviceObservedState::Unavailable
                | DeviceObservedState::Unknown => {}
            }
        } else if device.presence == Some(DevicePresence::Disconnected) {
            // Reconnecting only while a route can come back by itself: a Wi-Fi route was listed when
            // the device was last seen (even behind an active cable). A device that was on the cable
            // alone comes back only when it is plugged in again, so it shows as disconnected (the use
            // request stays and resumes on the plug).
            // A denied Local Network does not come back by itself either: only the user allowing it
            // does.
            let denied_local_network = device.diagnostic.as_ref().is_some_and(|diagnostic| {
                diagnostic.code == PhysicalDeviceDiagnostic::LocalNetworkDenied.as_str()
            });
            let wireless_may_return = device.last_had_wireless_route && !denied_local_network;
            return if usage.is_some_and(|usage| usage.requested) && wireless_may_return {
                Self::Reconnecting
            } else {
                Self::Disconnected
            };
        }
        if held_by_another_trail {
            return Self::InUseByOtherTrail;
        }
        if physical
            && (device.diagnostic.is_some()
                || device.observed_state != DeviceObservedState::Started)
        {
            return Self::NeedsAttention;
        }
        match usage.map_or(DeviceUsageState::Free, |usage| usage.state) {
            DeviceUsageState::Opening => Self::Opening,
            DeviceUsageState::Reconnecting => Self::Reconnecting,
            DeviceUsageState::InUse => Self::InUse,
            DeviceUsageState::Failed => Self::Failed,
            DeviceUsageState::Free if physical => Self::Connected,
            DeviceUsageState::Free => Self::On,
        }
    }
}
