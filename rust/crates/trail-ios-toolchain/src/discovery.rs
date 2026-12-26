use std::collections::{BTreeMap, HashMap};

use serde::Deserialize;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};

/// Pure conversion of `simctl list devices --json` output into Trail's canonical device model.
pub struct IosSimulatorDiscoveryParser;

impl IosSimulatorDiscoveryParser {
    pub fn parse(data: &[u8], observed_monotonic_nanoseconds: u64) -> TrailResult<Vec<DeviceDescriptor>> {
        let document: SimctlDocument = serde_json::from_slice(data).map_err(|_| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not decode the iOS Simulator device list.")
                .retryable(true)
                .detail("source", "xcrun simctl list devices --json")
        })?;
        let mut descriptors = Vec::new();
        for (runtime, devices) in document.devices.unwrap_or_default() {
            if !runtime.starts_with("com.apple.CoreSimulator.SimRuntime.iOS-") {
                continue;
            }
            for device in devices.iter().filter(|device| device.is_available()) {
                let Some(udid) = non_empty(device.udid.as_deref()) else { continue };
                let observed_state = observed_state(device.state.as_deref());
                let mut init = DeviceDescriptorInit::new(
                    DeviceId::new(DeviceNamespace::IosSimulator, udid)?,
                    non_empty(device.name.as_deref()).unwrap_or(udid),
                    runtime.clone(),
                    observed_state,
                    observed_monotonic_nanoseconds,
                );
                init.hardware_model = non_empty(device.device_type_identifier.as_deref()).map(str::to_owned);
                init.boot_identity = boot_identity(observed_state, device.last_booted_at.as_deref(), &runtime);
                descriptors.push(DeviceDescriptor::new(init)?);
            }
        }
        descriptors.sort_by(|a, b| (&a.name, &a.device_id).cmp(&(&b.name, &b.device_id)));
        Ok(descriptors)
    }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4` -> `27.2`.
    pub fn version_text(runtime_identifier: &str) -> Option<String> {
        let (_, version) = runtime_identifier.split_once("SimRuntime.iOS-")?;
        let parts: Vec<&str> =
            version.split('-').filter(|part| !part.is_empty()).take_while(|part| part.parse::<i64>().is_ok()).collect();
        (!parts.is_empty()).then(|| parts.join("."))
    }
}

fn observed_state(simctl_state: Option<&str>) -> DeviceObservedState {
    match simctl_state.map(|state| state.trim().to_lowercase()).as_deref() {
        Some("shutdown") => DeviceObservedState::Stopped,
        Some("booted") => DeviceObservedState::Started,
        Some("creating" | "booting" | "shutting down") => DeviceObservedState::Transitioning,
        Some("unavailable") => DeviceObservedState::Unavailable,
        _ => DeviceObservedState::Unknown,
    }
}

fn boot_identity(state: DeviceObservedState, last_booted_at: Option<&str>, runtime: &str) -> Option<String> {
    let booted = non_empty(last_booted_at).filter(|_| state == DeviceObservedState::Started)?;
    // Length prefixes make the token unambiguous even if a future runtime identifier or timestamp
    // contains the separator. The source values remain inspectable in diagnostics.
    Some(format!("simctl-boot:{}:{runtime}:{}:{booted}", runtime.len(), booted.len()))
}

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|value| !value.is_empty())
}

#[derive(Deserialize)]
struct SimctlDocument {
    devices: Option<BTreeMap<String, Vec<SimctlDevice>>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SimctlDevice {
    udid: Option<String>,
    name: Option<String>,
    state: Option<String>,
    is_available: Option<bool>,
    availability: Option<String>,
    availability_error: Option<String>,
    last_booted_at: Option<String>,
    /// The device type (`com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`): its hardware model.
    device_type_identifier: Option<String>,
}

impl SimctlDevice {
    fn is_available(&self) -> bool {
        if let Some(available) = self.is_available {
            return available;
        }
        if non_empty(self.availability_error.as_deref()).is_some() {
            return false;
        }
        // Older simctl payloads omitted availability for usable devices. An explicit false or
        // availability error above still fails closed for unavailable devices.
        self.availability.as_ref().is_none_or(|text| !text.to_lowercase().contains("unavailable"))
    }
}

/// The commercial name of each Simulator device type (`simctl list -j devicetypes`): its `name`
/// ("iPhone 17 Pro") by its `identifier` (`com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro`).
/// The device type's name is the model's own name, also for a device type newer than this macOS's
/// device-model catalog.
pub fn parse_ios_simulator_device_type_names(data: &[u8]) -> serde_json::Result<HashMap<String, String>> {
    #[derive(Deserialize)]
    struct Document {
        devicetypes: Vec<DeviceType>,
    }
    #[derive(Deserialize)]
    struct DeviceType {
        identifier: String,
        name: Option<String>,
    }
    let document: Document = serde_json::from_slice(data)?;
    Ok(document
        .devicetypes
        .into_iter()
        .filter(|kind| !kind.identifier.is_empty())
        .filter_map(|kind| Some((kind.identifier, non_empty(kind.name.as_deref())?.to_owned())))
        .collect())
}
