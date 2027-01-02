//! The accessibility settings CoreSimulator reads and changes from the host.

use async_trait::async_trait;
use objc2::sel;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::{AccessibilitySettingKey, AccessibilitySettingsCatalog};

use crate::bridge::{IosSimulatorAccessibilityBridge, blocking, booted_device, device_line};
use crate::native::{SettingRefusal, integer_setting, set_boolean_setting, set_integer_setting};
use crate::settings::IosSimulatorHostAccessibilitySettingsControlling;

fn not_host_backed() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The requested accessibility setting is not host-backed.")
}

fn unreadable_setting(key: AccessibilitySettingKey, raw: i64) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The iOS Simulator accessibility setting is unreadable.")
        .retryable(true)
        .detail("setting", key.as_str())
        .detail("rawValue", raw.to_string())
}

fn mutation_failure(key: AccessibilitySettingKey, refusal: SettingRefusal) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The iOS Simulator accessibility setting could not be applied.",
    )
    .retryable(true)
    .detail("setting", key.as_str())
    .detail("cause", refusal.unwrap_or_else(|| "unknown".to_owned()))
}

/// The setting's step for what the device holds.
fn host_value(key: AccessibilitySettingKey, raw: i64) -> TrailResult<String> {
    let value = match key {
        AccessibilitySettingKey::Appearance => match raw {
            1 => Some("light"),
            2 => Some("dark"),
            _ => None,
        },
        AccessibilitySettingKey::TextSize => usize::try_from(raw)
            .ok()
            .and_then(|position| position.checked_sub(1))
            .and_then(|index| AccessibilitySettingsCatalog::IOS_CONTENT_SIZES.get(index).copied()),
        AccessibilitySettingKey::IncreaseContrast => (raw >= 1).then_some(if raw > 1 { "on" } else { "off" }),
        _ => return Err(not_host_backed()),
    };
    value.map(str::to_owned).ok_or_else(|| unreadable_setting(key, raw))
}

#[async_trait]
impl IosSimulatorHostAccessibilitySettingsControlling for IosSimulatorAccessibilityBridge {
    async fn read_host_setting(&self, key: AccessibilitySettingKey, device_udid: &str) -> TrailResult<String> {
        if !key.is_fast_host_setting() {
            return Err(not_host_backed());
        }
        let (resolver, udid) = (self.resolver.clone(), device_udid.to_owned());
        blocking(move |_| {
            let _turn = device_line(&udid).take();
            let device = booted_device(&udid, &resolver)?;
            let selector = match key {
                AccessibilitySettingKey::Appearance => sel!(currentUIInterfaceStyle),
                AccessibilitySettingKey::TextSize => sel!(currentContentSizeCategory),
                _ => sel!(currentIncreaseContrastMode),
            };
            host_value(key, integer_setting(&device, selector)?)
        })
        .await
    }

    async fn set_host_setting(&self, key: AccessibilitySettingKey, value: &str, device_udid: &str) -> TrailResult<()> {
        AccessibilitySettingsCatalog::validate(key, value, &AccessibilitySettingsCatalog::ios())?;
        if !key.is_fast_host_setting() {
            return Err(not_host_backed());
        }
        let (resolver, udid, value) = (self.resolver.clone(), device_udid.to_owned(), value.to_owned());
        blocking(move |_| {
            let _turn = device_line(&udid).take();
            let device = booted_device(&udid, &resolver)?;
            let refused = match key {
                AccessibilitySettingKey::Appearance => set_integer_setting(
                    &device,
                    sel!(setUIInterfaceStyle:error:),
                    if value == "light" { 1 } else { 2 },
                )?,
                AccessibilitySettingKey::TextSize => {
                    let index = AccessibilitySettingsCatalog::IOS_CONTENT_SIZES
                        .iter()
                        .position(|size| *size == value)
                        .ok_or_else(|| unreadable_setting(key, -1))?;
                    set_integer_setting(&device, sel!(setContentSizeCategory:error:), index as i64 + 1)?
                }
                _ => set_boolean_setting(&device, sel!(setIncreaseContrastEnabled:error:), value == "on")?,
            };
            refused.map_err(|refusal| mutation_failure(key, refusal))
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_values_are_the_catalogs_steps_and_anything_else_is_unreadable() {
        use AccessibilitySettingKey as Key;
        assert_eq!(host_value(Key::Appearance, 1).ok().as_deref(), Some("light"));
        assert_eq!(host_value(Key::Appearance, 2).ok().as_deref(), Some("dark"));
        assert_eq!(host_value(Key::TextSize, 1).ok().as_deref(), Some("XS"));
        assert_eq!(host_value(Key::TextSize, 12).ok().as_deref(), Some("AX5"));
        assert_eq!(host_value(Key::IncreaseContrast, 1).ok().as_deref(), Some("off"));
        assert_eq!(host_value(Key::IncreaseContrast, 2).ok().as_deref(), Some("on"));
        for (key, raw) in [(Key::Appearance, 0), (Key::TextSize, 0), (Key::TextSize, 13), (Key::IncreaseContrast, 0)] {
            assert_eq!(host_value(key, raw), Err(unreadable_setting(key, raw)));
        }
    }
}
