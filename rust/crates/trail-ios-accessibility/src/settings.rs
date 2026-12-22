//! The two ways an accessibility setting is read and changed: from the host, and by a helper that
//! runs inside the Simulator.

use std::collections::HashMap;

use async_trait::async_trait;
use serde_json::Value;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{IosSimulatorGuestHelper, IosSimulatorGuestHelperRecipe};
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{AccessibilitySettingKey, AccessibilitySettingState, AccessibilitySettingsCatalog};

static LOG: Logger = Logger::new(Area::Ios, "accessibility.settings-helper");

/// The preference files the accessibility settings persist to, in the `Library/Preferences` folder
/// of the device's data directory: the `AXS` toggles and contrast (`com.apple.Accessibility`), the
/// content size (`com.apple.UIKit`), the appearance, the global domain the display settings fall
/// back to, and VoiceOver's speaking rate (`com.apple.SpeakSelection`, written by `AXSettings`).
/// cfprefsd replaces them atomically. A change to any of them is a signal to read again, not only a
/// setting the catalog lists: the reader drops an unchanged reading.
pub const IOS_ACCESSIBILITY_SETTINGS_PREFERENCE_FILES: [&str; 5] = [
    "com.apple.Accessibility.plist",
    "com.apple.SpeakSelection.plist",
    "com.apple.UIKit.plist",
    "com.apple.uikitservices.userInterfaceStyleMode.plist",
    ".GlobalPreferences.plist",
];

#[async_trait]
pub trait IosSimulatorHostAccessibilitySettingsControlling: Send + Sync {
    async fn read_host_setting(&self, key: AccessibilitySettingKey, device_udid: &str) -> TrailResult<String>;

    async fn set_host_setting(&self, key: AccessibilitySettingKey, value: &str, device_udid: &str) -> TrailResult<()>;
}

#[async_trait]
pub trait IosSimulatorGuestAccessibilitySettingsControlling: Send + Sync {
    async fn read_guest_settings(
        &self,
        device_udid: &str,
    ) -> TrailResult<HashMap<AccessibilitySettingKey, AccessibilitySettingState>>;

    async fn set_guest_setting(&self, key: AccessibilitySettingKey, value: &str, device_udid: &str) -> TrailResult<()>;
}

pub struct IosSimulatorGuestAccessibilitySettingsController {
    helper: IosSimulatorGuestHelper,
}

impl IosSimulatorGuestAccessibilitySettingsController {
    pub const RECIPE: IosSimulatorGuestHelperRecipe = IosSimulatorGuestHelperRecipe {
        name: "trail-sim-accessibility-settings",
        source: Some(include_str!(
            "../../../../Sources/Platforms/iOS/TrailIOSSimulatorTools/Resources/trail-sim-accessibility-settings.m"
        )),
        version: "v3",
        frameworks: &["CoreFoundation"],
        entitlements: &[],
        deployment_target: IosSimulatorGuestHelperRecipe::DEFAULT_DEPLOYMENT_TARGET,
    };

    pub fn new(configuration: IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        Self { helper: IosSimulatorGuestHelper::new(Self::RECIPE, configuration, command_executor) }
    }

    async fn run_helper(&self, device_udid: &str, arguments: &[&str]) -> TrailResult<String> {
        let arguments: Vec<String> = arguments.iter().map(|argument| (*argument).to_owned()).collect();
        let result = self.helper.run(device_udid, &arguments).await?;
        if !result.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS accessibility settings helper failed.",
            )
            .retryable(true)
            .detail("settingHelper", result.standard_error));
        }
        Ok(result.standard_output)
    }
}

/// The keys the guest helper owns, in catalog order.
pub(crate) fn guest_setting_keys() -> impl Iterator<Item = AccessibilitySettingKey> {
    AccessibilitySettingsCatalog::ios().into_iter().map(|row| row.key).filter(|key| !key.is_fast_host_setting())
}

fn unsupported(key: AccessibilitySettingKey, reason: impl Into<String>) -> TrailResult<AccessibilitySettingState> {
    AccessibilitySettingState::new(key, None, false, Some(reason.into()))
}

/// The helper's `status` answer: one object per setting, `supported` with a `value` or a `reason`.
fn guest_states(output: &str) -> TrailResult<HashMap<AccessibilitySettingKey, AccessibilitySettingState>> {
    let Ok(Value::Object(object)) = serde_json::from_str::<Value>(output) else {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The iOS accessibility settings helper returned invalid JSON.",
        ));
    };
    let catalog = AccessibilitySettingsCatalog::ios();
    let mut states = HashMap::new();
    for key in guest_setting_keys() {
        let state = object.get(key.as_str()).and_then(Value::as_object);
        // A Foundation boolean also reads from the numbers 0 and 1.
        let supported = state.and_then(|state| match state.get("supported")? {
            Value::Bool(supported) => Some(*supported),
            number => match number.as_i64() {
                Some(0) => Some(false),
                Some(1) => Some(true),
                _ => None,
            },
        });
        let (Some(state), Some(supported)) = (state, supported) else {
            states.insert(key, unsupported(key, "The helper omitted or malformed this setting.")?);
            continue;
        };
        let value = state.get("value").and_then(Value::as_str).filter(|_| supported);
        let read = match value {
            Some(value) => match AccessibilitySettingsCatalog::validate(key, value, &catalog) {
                Ok(()) => AccessibilitySettingState::new(key, Some(value.to_owned()), true, None)?,
                Err(error) => {
                    LOG.debug(
                        "Accessibility helper value rejected",
                        &[
                            ("setting", LogValue::public(key.as_str())),
                            ("value", LogValue::private(value)),
                            ("cause", LogValue::error(&error)),
                        ],
                    );
                    unsupported(key, format!("The helper returned an unsupported value: {value}."))?
                }
            },
            None => unsupported(
                key,
                state.get("reason").and_then(Value::as_str).unwrap_or("The private setting is unavailable."),
            )?,
        };
        states.insert(key, read);
    }
    Ok(states)
}

#[async_trait]
impl IosSimulatorGuestAccessibilitySettingsControlling for IosSimulatorGuestAccessibilitySettingsController {
    async fn read_guest_settings(
        &self,
        device_udid: &str,
    ) -> TrailResult<HashMap<AccessibilitySettingKey, AccessibilitySettingState>> {
        guest_states(&self.run_helper(device_udid, &["status"]).await?)
    }

    async fn set_guest_setting(&self, key: AccessibilitySettingKey, value: &str, device_udid: &str) -> TrailResult<()> {
        if key.is_fast_host_setting() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The guest helper cannot mutate a host accessibility setting.",
            ));
        }
        AccessibilitySettingsCatalog::validate(key, value, &AccessibilitySettingsCatalog::ios())?;
        self.run_helper(device_udid, &["set", key.as_str(), value]).await.map(drop)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_helpers_answer_is_read_setting_by_setting() {
        let states = guest_states(
            r#"{"bold-text":{"supported":true,"value":"on"},
                "reduce-motion":{"supported":true,"value":"maybe"},
                "button-shapes":{"supported":false,"reason":"Private symbol unavailable."},
                "invert-colors":{"value":"on"}}"#,
        )
        .expect("an object");
        let reason = |key| states[&key].reason.clone().unwrap_or_default();
        assert_eq!(states[&AccessibilitySettingKey::BoldText].value.as_deref(), Some("on"));
        assert_eq!(reason(AccessibilitySettingKey::ReduceMotion), "The helper returned an unsupported value: maybe.");
        assert_eq!(reason(AccessibilitySettingKey::ButtonShapes), "Private symbol unavailable.");
        assert_eq!(reason(AccessibilitySettingKey::InvertColors), "The helper omitted or malformed this setting.");
        assert_eq!(reason(AccessibilitySettingKey::ColorFilter), "The helper omitted or malformed this setting.");
        assert_eq!(states.len(), guest_setting_keys().count());
        assert_eq!(guest_states("[]").map_err(|error| error.code), Err(TrailErrorCode::ProtocolMismatch));
    }
}
