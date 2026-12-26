//! What a failed install through `devicectl` means.
//!
//! The shape of the failure JSON has not been captured from a device, so nothing here depends on
//! one layout: the `error` object (when there is one) is walked for its strings, and the message is
//! the first of the usual Foundation keys found (`NSLocalizedDescription`,
//! `localizedDescription`, `NSLocalizedFailureReason`, as a plain string or as
//! `{"string": ...}`), then the last line of standard error. Anything unknown still gives the
//! general install error that keeps the tool's message.

use std::collections::HashMap;

use serde_json::Value;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceFailureMapper, IosDeviceHostInstallFailure,
    IosDeviceHostInstallInterruption,
};
use trail_logging::LogValue;
use trail_runtime::SessionComponentFailure;

use crate::application_provider::LOG;

pub(crate) const MESSAGE_LIMIT: usize = 400;
const TEXT_LIMIT: usize = 4_000;
const MESSAGE_KEYS: [&str; 3] = ["NSLocalizedDescription", "localizedDescription", "NSLocalizedFailureReason"];
const MAXIMUM_DEPTH: usize = 8;

pub(crate) const FALLBACK_MESSAGE: &str = "devicectl reported a failure without a message";

/// What could be read from a failed `devicectl device install app`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosDeviceHostInstallReading {
    /// The tool's own message, short, for the person.
    pub message: String,
    /// Everything the tool said about the failure (error text and standard error), for matching
    /// causes.
    pub text: String,
}

pub struct IosDeviceHostInstallFailureMapper;

impl IosDeviceHostInstallFailureMapper {
    pub fn read(failure: &IosDeviceHostInstallFailure) -> IosDeviceHostInstallReading {
        let standard_error = failure.standard_error.trim();
        let mut collected = Collected::default();
        if let Some(data) = failure.output_json.as_deref().filter(|data| !data.is_empty()) {
            match serde_json::from_slice::<Value>(data) {
                Ok(root) => {
                    if let Some(error) = root.get("error") {
                        collect(error, None, 0, &mut collected);
                    }
                }
                Err(error) => {
                    LOG.debug("devicectl install output was not JSON", &[("error", LogValue::error(&error))]);
                }
            }
        }
        let last_line = standard_error.split(['\n', '\r']).rfind(|line| !line.is_empty());
        let chosen = MESSAGE_KEYS
            .iter()
            .find_map(|key| collected.by_key.get(*key).map(String::as_str))
            .or(last_line)
            .unwrap_or(FALLBACK_MESSAGE);
        let text = collected
            .strings
            .iter()
            .map(String::as_str)
            .chain([standard_error])
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join(" | ");
        IosDeviceHostInstallReading {
            message: chosen.trim().chars().take(MESSAGE_LIMIT).collect(),
            text: text.chars().take(TEXT_LIMIT).collect(),
        }
    }

    /// The error for a command that ran and failed. The device is untouched or unchanged as far as
    /// this says, and the Session goes on.
    pub fn trail_error(failure: &IosDeviceHostInstallFailure, device_id: &DeviceId) -> TrailError {
        let error = |code, message: String| TrailError::new(code, message).detail("deviceId", device_id.as_str());
        if failure.termination.starts_with("signaled") {
            // The tool was killed, not finished: the transfer may have completed first.
            return error(
                TrailErrorCode::ActionOutcomeUnknown,
                "The install through CoreDevice was stopped before it finished. The app may still have reached the \
                 device: read the app list before installing again."
                    .to_owned(),
            )
            .generation_intact();
        }
        let reading = Self::read(failure);
        if let Some(diagnostic) = IosDeviceFailureMapper::map(&reading.text, IosDeviceFailureContext::Install) {
            let mut mapped =
                error(TrailErrorCode::InvalidArgument, diagnostic.message).detail("reason", diagnostic.code);
            for field in diagnostic.fields {
                mapped = mapped.detail(field.key, field.value);
            }
            return mapped.generation_intact();
        }
        let lowered = reading.text.to_lowercase();
        if matches_locked(&lowered) {
            return error(
                TrailErrorCode::DeviceNotReady,
                "The device is locked, so the app could not be installed. Ask the user to unlock it, then retry. \
                 Trail never unlocks a device."
                    .to_owned(),
            )
            .retryable(true)
            .detail("reason", PhysicalDeviceDiagnostic::RequiresUnlock.as_str())
            .generation_intact();
        }
        if matches_unavailable(&lowered) {
            return error(
                TrailErrorCode::DeviceNotReady,
                "CoreDevice cannot reach the device right now, so the app could not be installed. Check the cable \
                 or the Wi-Fi connection, then retry."
                    .to_owned(),
            )
            .retryable(true)
            .detail("reason", PhysicalDeviceDiagnostic::DeviceDisconnected.as_str())
            .generation_intact();
        }
        error(
            TrailErrorCode::CapabilityUnavailable,
            format!("Installing the app through CoreDevice failed: {}", reading.message),
        )
        .detail("reason", IosDeviceFailureContainment::DEVICE_REFUSED_REASON)
        .generation_intact()
    }

    /// A command that started and was stopped: the app may be on the device.
    pub fn interruption(kind: IosDeviceHostInstallInterruption, device_id: &DeviceId) -> TrailError {
        let message = match kind {
            IosDeviceHostInstallInterruption::TimedOut => {
                "The install through CoreDevice did not finish in time. The app may still have reached the device: \
                 read the app list before installing again."
            }
            IosDeviceHostInstallInterruption::Cancelled => {
                "The install through CoreDevice was cancelled after it started. The app may still have reached the \
                 device: read the app list before installing again."
            }
        };
        TrailError::new(TrailErrorCode::ActionOutcomeUnknown, message)
            .detail("deviceId", device_id.as_str())
            .generation_intact()
    }
}

// The wording of these causes has not been captured from a device: they are matched on the tool's
// text, the way `IosDeviceFailureMapper` matches the library's, and fall back to the general error.
fn matches_locked(text: &str) -> bool {
    ["device is locked", "device was locked", "device locked", "locked device", "passcode", "unlock the device"]
        .iter()
        .any(|marker| text.contains(marker))
}

fn matches_unavailable(text: &str) -> bool {
    ["not connected", "no devices matched", "device is unavailable", "could not connect", "unable to connect"]
        .iter()
        .any(|marker| text.contains(marker))
}

#[derive(Default)]
struct Collected {
    strings: Vec<String>,
    by_key: HashMap<String, String>,
}

fn collect(value: &Value, key: Option<&str>, depth: usize, collected: &mut Collected) {
    if depth > MAXIMUM_DEPTH {
        return;
    }
    match value {
        Value::String(string) if !string.is_empty() => {
            collected.strings.push(string.clone());
            if let Some(key) = key.filter(|key| MESSAGE_KEYS.contains(key)) {
                collected.by_key.entry(key.to_owned()).or_insert_with(|| string.clone());
            }
        }
        Value::Object(object) => {
            let mut keys: Vec<&String> = object.keys().collect();
            keys.sort();
            for child_key in keys {
                // `{"NSLocalizedDescription": {"string": "..."}}`: the text belongs to the outer key.
                let effective = if child_key == "string" { key } else { Some(child_key.as_str()) };
                if let Some(child) = object.get(child_key) {
                    collect(child, effective, depth + 1, collected);
                }
            }
        }
        Value::Array(elements) => {
            for element in elements {
                collect(element, key, depth + 1, collected);
            }
        }
        _ => {}
    }
}
