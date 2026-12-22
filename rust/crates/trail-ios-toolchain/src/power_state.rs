use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{TrailErrorCode, TrailResult};
use trail_device::DeviceObservedState;
use trail_logging::LogValue;

use crate::LOG;
use crate::native::{IosSimulatorPrivateFrameworks, PlatformObject, resolve_simulator_device};
use crate::toolchain_resolver::IosSimulatorToolchainResolver;

/// Reads a Simulator's power state in process through CoreSimulator, cheap enough for the Runtime's
/// power watch to ask several times a second. CoreSimulator loads on first use and each device
/// resolves once.
#[derive(Clone)]
pub struct IosSimulatorPowerStateReader {
    resolver: IosSimulatorToolchainResolver,
    state: Arc<Mutex<State>>,
}

#[derive(Default)]
struct State {
    frameworks: Option<IosSimulatorPrivateFrameworks>,
    devices: HashMap<String, PlatformObject>,
}

impl IosSimulatorPowerStateReader {
    pub fn new(resolver: IosSimulatorToolchainResolver) -> Self {
        Self { resolver, state: Arc::default() }
    }

    /// `None` when CoreSimulator cannot be read: the watch then leaves the Session alone.
    pub async fn state(&self, udid: &str) -> Option<DeviceObservedState> {
        let (reader, device) = (self.clone(), udid.to_owned());
        let read = tokio::task::spawn_blocking(move || {
            reader.device(&device).map(|device| observed_power_state(device.unsigned("state")))
        });
        let failure = match read.await {
            Ok(Ok(state)) => return Some(state),
            Ok(Err(error)) => LogValue::error(&error),
            Err(error) => LogValue::error(&error),
        };
        LOG.debug("Could not read the power state of a Simulator", &[("udid", LogValue::id(udid)), ("cause", failure)]);
        None
    }

    fn device(&self, udid: &str) -> TrailResult<PlatformObject> {
        // One caller at a time loads the frameworks; the entries it adds are complete when it ends.
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(device) = state.devices.get(udid) {
            return Ok(device.clone());
        }
        let frameworks = match state.frameworks.take() {
            Some(frameworks) => frameworks,
            None => IosSimulatorPrivateFrameworks::load_active(false, &self.resolver)
                .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?,
        };
        let resolved =
            resolve_simulator_device(udid, &frameworks.toolchain, false, TrailErrorCode::CapabilityUnavailable);
        state.frameworks = Some(frameworks);
        let resolved = resolved?;
        state.devices.insert(udid.to_owned(), resolved.clone());
        Ok(resolved)
    }
}

/// CoreSimulator's `SimDeviceState`: 0 creating, 1 shutdown, 2 booting, 3 booted, 4 shutting down.
pub fn observed_power_state(raw: Option<u64>) -> DeviceObservedState {
    match raw {
        Some(1) => DeviceObservedState::Stopped,
        Some(3) => DeviceObservedState::Started,
        Some(0 | 2 | 4) => DeviceObservedState::Transitioning,
        _ => DeviceObservedState::Unknown,
    }
}
