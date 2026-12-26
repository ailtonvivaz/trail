//! The device-state tools of a physical iPhone: location simulation, regional settings, the
//! clipboard and appearance/accessibility settings. Each one is its own trait (so a fake implements
//! only what its test needs). Policy (confirmation, what to put back) is the provider's.

use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_device::DeviceRestoreKey;

use crate::{IosDeviceChannel, IosDeviceChannelEventHandler, IosDeviceServiceFailure};

/// Location simulation over the instruments hub (a developer disk image must be mounted; without one
/// the call is `Unsupported`). The simulation lives on the device only while the generation keeps the
/// connection that set it.
#[async_trait]
pub trait IosDeviceLocationServices: Send + Sync {
    /// Starts the simulation at the coordinates, or moves the running one. Coordinates are
    /// range-checked by the library (`Rejected`).
    async fn simulate_location(&self, latitude: f64, longitude: f64) -> Result<(), IosDeviceServiceFailure>;

    /// Ends any simulation, whether this generation holds it or an earlier daemon left it. A device
    /// that is not simulating stays as it is.
    async fn clear_simulated_location(&self) -> Result<(), IosDeviceServiceFailure>;
}

/// What a physical iPhone's lockdown says about language, region and time zone.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceRegionalValues {
    /// `Language` of `com.apple.international` ("pt-BR"): the first preferred language.
    pub language: Option<String>,
    /// `Locale` of `com.apple.international` ("pt_BR"): the region format.
    pub locale: Option<String>,
    /// `TimeZone` (global domain): the zone in effect, whether the device set it itself or was told
    /// to.
    pub time_zone: Option<String>,
    /// `SupportedLocales`: the only values a `Locale` write takes (the device refuses any other, such
    /// as `pt_US`); `None` when the device did not say.
    pub supported_locales: Option<Vec<String>>,
    /// `SupportedLanguages`: the only values a `Language` write takes (`it`, not `it-IT`); `None`
    /// when not said.
    pub supported_languages: Option<Vec<String>>,
}

/// Language, region and time zone over lockdown (no tunnel); the time zone is only read (iOS ignores
/// a write of it). The device accepting a write is not the system applying it, so the caller reads
/// again.
#[async_trait]
pub trait IosDeviceRegionalServices: Send + Sync {
    async fn read_regional(&self) -> Result<IosDeviceRegionalValues, IosDeviceServiceFailure>;

    /// Writes the values given; `None` leaves one as it is.
    async fn write_regional(&self, language: Option<&str>, locale: Option<&str>)
    -> Result<(), IosDeviceServiceFailure>;
}

/// What the general pasteboard holds, as far as Trail reads it: text up to 4 MiB inline; anything
/// bigger or promised by its app is counted and never resolved (resolving can stall on a backgrounded
/// app).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceClipboardSnapshot {
    /// The device's monotonic change counter; `None` when it did not say.
    pub change_count: Option<i64>,
    pub item_count: i64,
    /// The declared types (UTIs) of the items, deduplicated, in the device's order.
    pub types: Vec<String>,
    /// The first text the snapshot carries inline.
    pub text: Option<String>,
    /// The pasteboard has text that was promised, not inlined (too large, or its app has not produced
    /// it).
    pub text_promised: bool,
    pub promised_count: i64,
    pub error_count: i64,
}

impl IosDeviceClipboardSnapshot {
    /// Content Trail cannot put back after replacing it with text: anything that is not inline text.
    pub fn has_content_text_cannot_restore(&self) -> bool {
        const TEXT_TYPES: [&str; 3] = ["public.utf8-plain-text", "public.plain-text", "public.text"];
        self.text_promised
            || self.promised_count > 0
            || self.error_count > 0
            || self.types.iter().any(|kind| !TEXT_TYPES.contains(&kind.as_str()))
    }
}

#[async_trait]
pub trait IosDeviceClipboardServices: Send + Sync {
    async fn read_clipboard(&self) -> Result<IosDeviceClipboardSnapshot, IosDeviceServiceFailure>;

    /// Replaces the general pasteboard with `text` (at most 4 MiB; longer is `Rejected`).
    async fn write_clipboard_text(&self, text: &str) -> Result<(), IosDeviceServiceFailure>;

    /// Opens the change channel: `events` receives `Element` = one `IosDeviceClipboardSnapshot`
    /// (JSON) per change the device pushes, then `Ended`. Same rules as every channel: it must not
    /// block; `close()` ends it.
    async fn open_clipboard_changes(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>;
}

/// The settings of the device's configuration service (the one behind Xcode's environment
/// overrides). A closed set: the library refuses a name outside it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum IosDeviceConfigurationSetting {
    Appearance,
    TextSize,
    ReduceMotion,
    ReduceTransparency,
    IncreaseContrast,
    ShowBorders,
    ColorFilter,
}

impl IosDeviceConfigurationSetting {
    pub const ALL: [Self; 7] = [
        Self::Appearance,
        Self::TextSize,
        Self::ReduceMotion,
        Self::ReduceTransparency,
        Self::IncreaseContrast,
        Self::ShowBorders,
        Self::ColorFilter,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Appearance => "appearance",
            Self::TextSize => "textSize",
            Self::ReduceMotion => "reduceMotion",
            Self::ReduceTransparency => "reduceTransparency",
            Self::IncreaseContrast => "increaseContrast",
            Self::ShowBorders => "showBorders",
            Self::ColorFilter => "colorFilter",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|setting| setting.as_str() == raw)
    }

    /// Whether the service can read it back. Increase Contrast is write-only, so Trail cannot keep
    /// its original value and does not change it.
    pub fn is_readable(self) -> bool {
        self != Self::IncreaseContrast
    }
}

/// Everything the configuration service answered for a read. A value is the setting's wire value as
/// JSON text: `"dark"`, `"medium"`, `true`,
/// `{"enabled":true,"filterType":"Protanopia","intensity":0.5}`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosDeviceConfigurationSnapshot {
    pub values: HashMap<IosDeviceConfigurationSetting, String>,
    /// Settings the device refused or answered in a shape Trail cannot read, with why.
    pub unreadable: HashMap<IosDeviceConfigurationSetting, String>,
}

#[async_trait]
pub trait IosDeviceConfigurationServices: Send + Sync {
    async fn read_settings(&self) -> Result<IosDeviceConfigurationSnapshot, IosDeviceServiceFailure>;

    /// Writes one setting; `value_json` is its wire value (`Rejected` when it does not fit the
    /// setting).
    async fn apply_setting(
        &self,
        setting: IosDeviceConfigurationSetting,
        value_json: &str,
    ) -> Result<(), IosDeviceServiceFailure>;
}

/// What the restore ledger keeps for one accessibility setting: the raw wire value the device had.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosDeviceConfigurationRestore {
    pub setting: IosDeviceConfigurationSetting,
    #[serde(rename = "valueJSON")]
    pub value_json: String,
}

/// What the ledger keeps for the clipboard: the text the device had, `None` when it held none (then
/// Trail puts back an empty text, the closest the service allows).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosDeviceClipboardRestore {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

/// What the ledger keeps for VoiceOver: whether it was on before the first toggle of the Session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosDeviceVoiceOverRestore {
    pub enabled: bool,
}

/// What the ledger keeps for location: the device was not being simulated (its real location).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct IosDeviceLocationRestore {
    pub simulated: bool,
}

/// The ledger keys of the accessibility settings.
pub trait IosDeviceRestoreKey: Sized {
    /// One ledger key per accessibility setting. `ReduceMotion` is `accessibility.reduceMotion`.
    fn accessibility(setting: IosDeviceConfigurationSetting) -> Self;

    /// The setting a ledger key stands for, when it is one of the accessibility keys.
    fn accessibility_setting(&self) -> Option<IosDeviceConfigurationSetting>;
}

impl IosDeviceRestoreKey for DeviceRestoreKey {
    fn accessibility(setting: IosDeviceConfigurationSetting) -> Self {
        match setting {
            IosDeviceConfigurationSetting::ReduceMotion => Self::ACCESSIBILITY_REDUCE_MOTION,
            _ => Self::new(format!("accessibility.{}", setting.as_str())),
        }
    }

    fn accessibility_setting(&self) -> Option<IosDeviceConfigurationSetting> {
        self.as_str().strip_prefix("accessibility.").and_then(IosDeviceConfigurationSetting::from_raw)
    }
}

/// The RSD service names behind each device-state tool.
pub struct IosDeviceServiceName;

impl IosDeviceServiceName {
    pub const DISPLAY: &'static str = "com.apple.coredevice.displayservice";
    pub const INSTRUMENTS: &'static str = "com.apple.instruments.dtservicehub";
    pub const PASTEBOARD: &'static str = "com.apple.coredevice.pasteboardservice";
    pub const CONFIGURATION: &'static str = "com.apple.coredevice.configuration";
}
