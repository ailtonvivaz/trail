//! The accessibility settings a platform has, their accepted values and the states read back.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AccessibilitySettingsReadMode {
    Fast,
    Full,
}

impl AccessibilitySettingsReadMode {
    pub const ALL: [Self; 2] = [Self::Fast, Self::Full];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Fast => "fast",
            Self::Full => "full",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Every accessibility setting Trail knows on any platform.
///
/// A device's catalog lists only the settings its platform has, in this canonical order; a
/// setting the platform lacks (button shapes on Android, display size on iOS) is absent from
/// that catalog rather than reported as unsupported.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AccessibilitySettingKey {
    Appearance,
    TextSize,
    DisplaySize,
    BoldText,
    IncreaseContrast,
    ReduceMotion,
    ReduceTransparency,
    ButtonShapes,
    InvertColors,
    ColorFilter,
}

impl AccessibilitySettingKey {
    pub const ALL: [Self; 10] = [
        Self::Appearance,
        Self::TextSize,
        Self::DisplaySize,
        Self::BoldText,
        Self::IncreaseContrast,
        Self::ReduceMotion,
        Self::ReduceTransparency,
        Self::ButtonShapes,
        Self::InvertColors,
        Self::ColorFilter,
    ];

    pub const CATALOG_ORDER: [Self; 10] = Self::ALL;

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Appearance => "appearance",
            Self::TextSize => "text-size",
            Self::DisplaySize => "display-size",
            Self::BoldText => "bold-text",
            Self::IncreaseContrast => "increase-contrast",
            Self::ReduceMotion => "reduce-motion",
            Self::ReduceTransparency => "reduce-transparency",
            Self::ButtonShapes => "button-shapes",
            Self::InvertColors => "invert-colors",
            Self::ColorFilter => "color-filter",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }

    pub fn is_fast_host_setting(self) -> bool {
        matches!(
            self,
            Self::Appearance | Self::TextSize | Self::IncreaseContrast
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AccessibilitySettingKind {
    Toggle,
    Choice,
}

/// One setting the platform has. `accepted_values` are the platform's own steps, recorded as the
/// platform names them (`L`, `AX1` on iOS; `1.15x`, a density in dpi on Android): data, never
/// translated. A choice may be empty when the device could not report its steps; its state is
/// then unsupported with a reason.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilitySettingDescriptor {
    pub key: AccessibilitySettingKey,
    pub kind: AccessibilitySettingKind,
    pub accepted_values: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl AccessibilitySettingDescriptor {
    pub fn new(
        key: AccessibilitySettingKey,
        kind: AccessibilitySettingKind,
        accepted_values: &[&str],
        note: Option<&str>,
    ) -> Self {
        Self {
            key,
            kind,
            accepted_values: accepted_values.iter().map(|&v| v.to_owned()).collect(),
            note: note.map(str::to_owned),
        }
    }
}

pub struct AccessibilitySettingsCatalog;

impl AccessibilitySettingsCatalog {
    /// `UIContentSizeCategory` in order, named as iOS abbreviates them.
    pub const IOS_CONTENT_SIZES: [&'static str; 12] = [
        "XS", "S", "M", "L", "XL", "XXL", "XXXL", "AX1", "AX2", "AX3", "AX4", "AX5",
    ];

    pub fn ios() -> Vec<AccessibilitySettingDescriptor> {
        use AccessibilitySettingKey as Key;
        use AccessibilitySettingKind::{Choice, Toggle};
        let row = AccessibilitySettingDescriptor::new;
        let on_off = ["on", "off"];
        vec![
            row(Key::Appearance, Choice, &["light", "dark"], None),
            row(Key::TextSize, Choice, &Self::IOS_CONTENT_SIZES, None),
            row(
                Key::BoldText,
                Toggle,
                &on_off,
                Some("Open applications may require relaunch."),
            ),
            row(Key::IncreaseContrast, Toggle, &on_off, None),
            row(Key::ReduceMotion, Toggle, &on_off, None),
            row(Key::ReduceTransparency, Toggle, &on_off, None),
            row(Key::ButtonShapes, Toggle, &on_off, None),
            row(
                Key::InvertColors,
                Toggle,
                &on_off,
                Some("Invert colors uses iOS Smart Invert."),
            ),
            row(
                Key::ColorFilter,
                Choice,
                &[
                    "none",
                    "grayscale",
                    "protanopia",
                    "deuteranopia",
                    "tritanopia",
                ],
                None,
            ),
        ]
    }

    /// Rejects a key the platform's catalog lacks (`capability_unavailable`) and a value outside
    /// the setting's steps (`invalid_argument`).
    pub fn validate(
        key: AccessibilitySettingKey,
        value: &str,
        catalog: &[AccessibilitySettingDescriptor],
    ) -> TrailResult<()> {
        let Some(descriptor) = catalog.iter().find(|descriptor| descriptor.key == key) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The platform has no such accessibility setting.",
            )
            .detail("setting", key.as_str()));
        };
        if !descriptor.accepted_values.iter().any(|step| step == value) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The accessibility setting value is not one of the platform's steps.",
            )
            .detail("setting", key.as_str())
            .detail("value", value)
            .detail("acceptedValues", descriptor.accepted_values.join(",")));
        }
        Ok(())
    }

    /// Whether `keys` is a duplicate-free subsequence of the canonical order.
    pub fn is_canonical(keys: &[AccessibilitySettingKey]) -> bool {
        let mut order = AccessibilitySettingKey::CATALOG_ORDER.iter();
        keys.iter()
            .all(|key| order.any(|candidate| candidate == key))
    }

    /// The keys a read of `mode` reports for a platform catalog.
    pub fn expected_keys(
        mode: AccessibilitySettingsReadMode,
        catalog: &[AccessibilitySettingDescriptor],
    ) -> Vec<AccessibilitySettingKey> {
        catalog
            .iter()
            .map(|descriptor| descriptor.key)
            .filter(|key| {
                mode != AccessibilitySettingsReadMode::Fast || key.is_fast_host_setting()
            })
            .collect()
    }

    /// A restore snapshot must name exactly the platform catalog's keys in canonical order.
    pub fn validate_restore_snapshot(
        settings: &[AccessibilitySettingState],
        catalog_keys: Option<&[AccessibilitySettingKey]>,
    ) -> TrailResult<()> {
        let keys: Vec<AccessibilitySettingKey> = settings.iter().map(|state| state.key).collect();
        if keys.is_empty()
            || !Self::is_canonical(&keys)
            || catalog_keys.is_some_and(|expected| expected != keys)
        {
            let named: Vec<&str> = keys.iter().map(|key| key.as_str()).collect();
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Accessibility restore requires one full settings snapshot of this platform.",
            )
            .detail("settings", named.join(",")));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AccessibilitySettingState {
    pub key: AccessibilitySettingKey,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl AccessibilitySettingState {
    pub fn new(
        key: AccessibilitySettingKey,
        value: Option<String>,
        supported: bool,
        reason: Option<String>,
    ) -> TrailResult<Self> {
        if supported != value.is_some()
            || !(supported || reason.is_some())
            || value.as_ref().is_some_and(|v| v.is_empty() || v.len() > 64)
        {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "Accessibility setting availability is inconsistent.",
            ));
        }
        Ok(Self {
            key,
            value,
            supported,
            reason,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct AccessibilitySettingsPayload {
    pub mode: AccessibilitySettingsReadMode,
    pub catalog: Vec<AccessibilitySettingDescriptor>,
    pub settings: Vec<AccessibilitySettingState>,
}

impl AccessibilitySettingsPayload {
    /// `catalog` is the platform's: only its settings, in canonical order. Every supported value
    /// must be one of its descriptor's steps.
    pub fn new(
        mode: AccessibilitySettingsReadMode,
        catalog: Vec<AccessibilitySettingDescriptor>,
        settings: Vec<AccessibilitySettingState>,
    ) -> TrailResult<Self> {
        let keys: Vec<AccessibilitySettingKey> = catalog.iter().map(|d| d.key).collect();
        let reported: Vec<AccessibilitySettingKey> = settings.iter().map(|s| s.key).collect();
        if catalog.is_empty()
            || !AccessibilitySettingsCatalog::is_canonical(&keys)
            || reported != AccessibilitySettingsCatalog::expected_keys(mode, &catalog)
        {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "Accessibility settings must follow the platform catalog in canonical order.",
            ));
        }
        for state in &settings {
            if let Some(value) = &state.value {
                AccessibilitySettingsCatalog::validate(state.key, value, &catalog)?;
            }
        }
        Ok(Self {
            mode,
            catalog,
            settings,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilitySettingsResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub mode: AccessibilitySettingsReadMode,
    pub catalog: Vec<AccessibilitySettingDescriptor>,
    pub settings: Vec<AccessibilitySettingState>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AccessibilitySettingMutationPayload {
    pub previous: AccessibilitySettingState,
    pub current: AccessibilitySettingState,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilitySettingMutationResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub previous: AccessibilitySettingState,
    pub current: AccessibilitySettingState,
}
