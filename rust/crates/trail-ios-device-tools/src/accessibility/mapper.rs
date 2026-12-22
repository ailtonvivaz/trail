//! Maps between Trail's accessibility vocabulary ([`AccessibilitySettingKey`] and the iOS steps of
//! the catalog) and the wire values of the device's configuration service.
//!
//! What the service has: appearance, text size, Reduce Motion, Reduce Transparency, Increase
//! Contrast (read by the `getdeviceincreasecontrast` action, see
//! [`IosDeviceConfigurationActions`]), Show Borders (which IS the iOS 27 Button Shapes) and the
//! color filter. What it does not have (bold text, invert colors, display size) is absent from the
//! catalog.
//!
//! The size names of the wire are camelCase (proven on a device); the color filter names are the
//! service's own. A name the tables do not know reads as an unsupported state with a reason (never a
//! wrong value), and a restore always writes back the raw wire value the device had, so an unknown
//! name is still put back exactly.

use serde_json::Value;
use trail_base::TrailResult;
use trail_ios_device_contracts::{
    IosDeviceConfigurationActions, IosDeviceConfigurationSetting, IosDeviceConfigurationSnapshot,
    IosDeviceServiceFailure, IosDeviceStateToolsConnection,
};
use trail_ios_device_diagnostics::IosDeviceToolsLog;
use trail_logging::LogValue;
use trail_tools::{
    AccessibilitySettingDescriptor, AccessibilitySettingKey, AccessibilitySettingState, AccessibilitySettingsCatalog,
};

/// `UIContentSizeCategory` step and the service's size name.
const TEXT_SIZE_WIRE_NAMES: [(&str, &str); 12] = [
    ("XS", "extraSmall"),
    ("S", "small"),
    ("M", "medium"),
    ("L", "large"),
    ("XL", "extraLarge"),
    ("XXL", "extraExtraLarge"),
    ("XXXL", "extraExtraExtraLarge"),
    ("AX1", "accessibilityMedium"),
    ("AX2", "accessibilityLarge"),
    ("AX3", "accessibilityExtraLarge"),
    ("AX4", "accessibilityExtraExtraLarge"),
    ("AX5", "accessibilityExtraExtraExtraLarge"),
];

/// Catalog color filter and the service's preset name.
const COLOR_FILTER_WIRE_NAMES: [(&str, &str); 4] = [
    ("grayscale", "Grayscale"),
    ("protanopia", "Protanopia"),
    ("deuteranopia", "Deuteranopia"),
    ("tritanopia", "Tritanopia"),
];

pub struct IosDeviceAccessibilityMapper;

impl IosDeviceAccessibilityMapper {
    /// The settings a physical iPhone offers, in the canonical catalog order.
    pub fn catalog() -> Vec<AccessibilitySettingDescriptor> {
        let mut catalog = AccessibilitySettingsCatalog::ios();
        catalog.retain(|descriptor| Self::setting(descriptor.key).is_some());
        catalog
    }

    pub fn catalog_keys() -> Vec<AccessibilitySettingKey> {
        Self::catalog().into_iter().map(|descriptor| descriptor.key).collect()
    }

    /// The service setting behind a catalog key.
    pub fn setting(key: AccessibilitySettingKey) -> Option<IosDeviceConfigurationSetting> {
        use AccessibilitySettingKey as Key;
        use IosDeviceConfigurationSetting as Setting;
        match key {
            Key::Appearance => Some(Setting::Appearance),
            Key::TextSize => Some(Setting::TextSize),
            Key::ReduceMotion => Some(Setting::ReduceMotion),
            Key::ReduceTransparency => Some(Setting::ReduceTransparency),
            Key::IncreaseContrast => Some(Setting::IncreaseContrast),
            Key::ButtonShapes => Some(Setting::ShowBorders),
            Key::ColorFilter => Some(Setting::ColorFilter),
            Key::DisplaySize | Key::BoldText | Key::InvertColors => None,
        }
    }

    /// The typed read plus Increase Contrast, which the typed read does not carry: it comes from its
    /// own action. A connection that cannot invoke it (or a device that refuses) lists it as
    /// unreadable, never as a wrong value.
    pub async fn read_snapshot(
        connection: &dyn IosDeviceStateToolsConnection,
    ) -> Result<IosDeviceConfigurationSnapshot, IosDeviceServiceFailure> {
        let mut snapshot = connection.configuration_services()?.read_settings().await?;
        if snapshot.values.contains_key(&IosDeviceConfigurationSetting::IncreaseContrast) {
            return Ok(snapshot);
        }
        let read = match connection.device_services() {
            Ok(services) => IosDeviceConfigurationActions::increase_contrast(&services).await,
            Err(failure) => Err(failure),
        };
        match read {
            Ok(enabled) => {
                snapshot.values.insert(IosDeviceConfigurationSetting::IncreaseContrast, enabled.to_string());
            }
            Err(error) => {
                IosDeviceToolsLog::STATE
                    .debug("increase contrast could not be read", &[("error", LogValue::error(&error))]);
                snapshot.unreadable.insert(
                    IosDeviceConfigurationSetting::IncreaseContrast,
                    "the increase contrast getter failed".to_owned(),
                );
            }
        }
        Ok(snapshot)
    }

    /// The state of `key` in a read. A setting the device refused, or whose value the tables do not
    /// know, is unsupported with a reason.
    pub fn state(
        key: AccessibilitySettingKey,
        snapshot: &IosDeviceConfigurationSnapshot,
    ) -> TrailResult<AccessibilitySettingState> {
        let unsupported = |reason: &str| AccessibilitySettingState::new(key, None, false, Some(reason.to_owned()));
        let Some(setting) = Self::setting(key) else { return unsupported("ios_device_setting_not_offered") };
        if let Some(reason) = snapshot.unreadable.get(&setting) {
            IosDeviceToolsLog::STATE.debug(
                "an accessibility setting could not be read",
                &[("setting", LogValue::private(key.as_str())), ("reason", LogValue::private(reason.as_str()))],
            );
            return unsupported("ios_device_setting_unreadable");
        }
        let Some(json) = snapshot.values.get(&setting) else { return unsupported("ios_device_setting_missing") };
        let Some(value) = Self::catalog_value(key, json) else {
            IosDeviceToolsLog::STATE.debug(
                "an accessibility setting has a value the tables do not know",
                &[("setting", LogValue::private(key.as_str())), ("raw", LogValue::private(json.as_str()))],
            );
            return unsupported("ios_device_value_unrecognized");
        };
        AccessibilitySettingState::new(key, Some(value), true, None)
    }

    /// The catalog value of a wire value, `None` when unknown.
    pub fn catalog_value(key: AccessibilitySettingKey, wire_json: &str) -> Option<String> {
        use AccessibilitySettingKey as Key;
        // A value that is not JSON is one the tables do not know; the caller logs it.
        let value: Value = serde_json::from_str(wire_json).ok()?;
        match key {
            Key::Appearance => value.as_str().filter(|name| ["light", "dark"].contains(name)).map(str::to_owned),
            Key::TextSize => {
                let name = value.as_str()?;
                TEXT_SIZE_WIRE_NAMES.iter().find(|(_, wire)| *wire == name).map(|(step, _)| (*step).to_owned())
            }
            Key::ReduceMotion | Key::ReduceTransparency | Key::IncreaseContrast | Key::ButtonShapes => {
                value.as_bool().map(|flag| if flag { "on" } else { "off" }.to_owned())
            }
            Key::ColorFilter => {
                if !value.get("enabled")?.as_bool()? {
                    return Some("none".to_owned());
                }
                let name = value.get("filterType")?.as_str()?;
                COLOR_FILTER_WIRE_NAMES
                    .iter()
                    .find(|(_, wire)| wire.eq_ignore_ascii_case(name))
                    .map(|(filter, _)| (*filter).to_owned())
            }
            Key::DisplaySize | Key::BoldText | Key::InvertColors => None,
        }
    }

    /// The wire value (JSON text) of a catalog value, `None` when the pair is not one the service
    /// takes.
    pub fn wire_json(key: AccessibilitySettingKey, value: &str) -> Option<String> {
        use AccessibilitySettingKey as Key;
        let text = |name: &str| Value::String(name.to_owned()).to_string();
        match key {
            Key::Appearance => ["light", "dark"].contains(&value).then(|| text(value)),
            Key::TextSize => TEXT_SIZE_WIRE_NAMES.iter().find(|(step, _)| *step == value).map(|(_, wire)| text(wire)),
            Key::ReduceMotion | Key::ReduceTransparency | Key::IncreaseContrast | Key::ButtonShapes => match value {
                "on" => Some("true".to_owned()),
                "off" => Some("false".to_owned()),
                _ => None,
            },
            Key::ColorFilter => {
                if value == "none" {
                    return Some(r#"{"enabled":false}"#.to_owned());
                }
                let (_, wire) = COLOR_FILTER_WIRE_NAMES.iter().find(|(filter, _)| *filter == value)?;
                Some(format!(r#"{{"enabled":true,"filterType":{}}}"#, text(wire)))
            }
            Key::DisplaySize | Key::BoldText | Key::InvertColors => None,
        }
    }
}
