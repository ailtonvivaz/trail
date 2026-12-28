//! A device's language, region, time zone and time: what it holds, what it takes and what a change
//! does to it.

use std::collections::HashSet;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::dates;

/// Which platform rules a device's regional settings follow. Providers report it; the effect of a
/// change is predicted from it (`RegionalEffect::predict`), the same for the Desktop, CLI and MCP.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum RegionalPlatform {
    /// Language, region and time zone live in the simulator's global preferences and its launchd
    /// environment; the clock is the Mac's.
    #[serde(rename = "iOSSimulator")]
    IosSimulator,
    /// Locale through the runner (shell identity), time zone and clock through the shell.
    #[serde(rename = "androidEmulator")]
    AndroidEmulator,
    /// A physical Android device: locale through the runner and time zone through the shell like
    /// the Emulator, and the clock too: the shell sets it without root (`cmd alarm set-time`,
    /// live on a moto g54, Android 15). A device that refuses it (an OEM without the shell's
    /// SET_TIME) fails the change and is put back on network time.
    #[serde(rename = "androidDevice")]
    AndroidDevice,
    /// A physical iPhone: language and region through lockdown, the time zone read only, no
    /// custom clock.
    #[serde(rename = "iOSDevice")]
    IosDevice,
    #[serde(rename = "iOSInstance")]
    IosInstance,
    #[serde(rename = "androidInstance")]
    AndroidInstance,
}

impl RegionalPlatform {
    pub const ALL: [Self; 6] = [
        Self::IosSimulator,
        Self::AndroidEmulator,
        Self::AndroidDevice,
        Self::IosDevice,
        Self::IosInstance,
        Self::AndroidInstance,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::IosSimulator => "iOSSimulator",
            Self::AndroidEmulator => "androidEmulator",
            Self::AndroidDevice => "androidDevice",
            Self::IosDevice => "iOSDevice",
            Self::IosInstance => "iOSInstance",
            Self::AndroidInstance => "androidInstance",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// How the device's time is set.
///
/// The iOS Simulator shares the Mac's kernel, so its clock cannot change: a custom time is either
/// drawn on the status bar only, or seen inside the app under test (and drawn on the status bar).
/// The Android Emulator changes its real clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RegionalTimeMode {
    /// iOS: the Mac's clock. Android: network time.
    Automatic,
    /// iOS only: the status bar shows the custom time; every app keeps the Mac's.
    StatusBar,
    /// iOS only: the app under test sees the custom time (relaunched) and the status bar shows
    /// it.
    Application,
    /// Android only: the device clock is set to the custom time.
    Manual,
}

impl RegionalTimeMode {
    pub const ALL: [Self; 4] = [Self::Automatic, Self::StatusBar, Self::Application, Self::Manual];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Automatic => "automatic",
            Self::StatusBar => "statusBar",
            Self::Application => "application",
            Self::Manual => "manual",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }

    pub fn uses_custom_time(self) -> bool {
        self != Self::Automatic
    }
}

/// The time setting: a mode and, for every mode but automatic, the custom time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "ClockSource", rename_all = "camelCase")]
#[non_exhaustive]
pub struct RegionalClock {
    pub mode: RegionalTimeMode,
    #[serde(serialize_with = "dates::optional::serialize", skip_serializing_if = "Option::is_none")]
    pub custom_time: Option<SystemTime>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClockSource {
    mode: RegionalTimeMode,
    #[serde(default, deserialize_with = "dates::optional::deserialize")]
    custom_time: Option<SystemTime>,
}

impl TryFrom<ClockSource> for RegionalClock {
    type Error = TrailError;

    fn try_from(source: ClockSource) -> TrailResult<Self> {
        Self::new(source.mode, source.custom_time)
    }
}

impl RegionalClock {
    pub const AUTOMATIC: Self = Self { mode: RegionalTimeMode::Automatic, custom_time: None };

    /// Rejects a custom time on automatic and a missing one on any other mode.
    pub fn new(mode: RegionalTimeMode, custom_time: Option<SystemTime>) -> TrailResult<Self> {
        if mode.uses_custom_time() != custom_time.is_some() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                if mode.uses_custom_time() {
                    "This time mode needs a custom time."
                } else {
                    "The automatic time takes no custom time."
                },
            )
            .detail("mode", mode.as_str()));
        }
        Ok(Self { mode, custom_time })
    }
}

/// The time zone setting.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "TimeZoneSource", into = "TimeZoneSource")]
pub enum RegionalTimeZone {
    /// iOS: the Mac's time zone. Android: network time zone.
    Automatic,
    /// An IANA identifier ("America/Sao_Paulo").
    Identifier(String),
}

#[derive(Clone, Serialize, Deserialize)]
struct TimeZoneSource {
    #[serde(skip_serializing_if = "Option::is_none")]
    automatic: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    identifier: Option<String>,
}

impl TryFrom<TimeZoneSource> for RegionalTimeZone {
    type Error = TrailError;

    fn try_from(source: TimeZoneSource) -> TrailResult<Self> {
        match source {
            TimeZoneSource { identifier: Some(identifier), .. } => Ok(Self::Identifier(identifier)),
            TimeZoneSource { automatic: Some(true), .. } => Ok(Self::Automatic),
            _ => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A time zone is either automatic or an IANA identifier.",
            )),
        }
    }
}

impl From<RegionalTimeZone> for TimeZoneSource {
    fn from(zone: RegionalTimeZone) -> Self {
        match zone {
            RegionalTimeZone::Automatic => Self { automatic: Some(true), identifier: None },
            RegionalTimeZone::Identifier(identifier) => Self { automatic: None, identifier: Some(identifier) },
        }
    }
}

/// A part of the regional settings a change can touch. The effect of a change is a table over
/// these (`RegionalCapabilities`), so every client reads the same rules from the core.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RegionalField {
    Languages,
    Region,
    TimeZone,
    /// A clock change to, from or within the in-app time (`RegionalTimeMode::Application`).
    ApplicationTime,
}

impl RegionalField {
    pub const ALL: [Self; 4] = [Self::Languages, Self::Region, Self::TimeZone, Self::ApplicationTime];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Languages => "languages",
            Self::Region => "region",
            Self::TimeZone => "timeZone",
            Self::ApplicationTime => "applicationTime",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// What the device itself offers to choose from, so a client lists only that. A `None` list is one
/// the platform does not restrict (every IANA zone, say); the values are the device's own spelling
/// (an iPhone lists `it`, not `it-IT`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalSupport {
    /// Languages the device takes, BCP 47.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub languages: Option<Vec<String>>,
    /// Regions the device takes, ISO 3166-1.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub regions: Option<Vec<String>>,
    /// Regions per language, when a region only pairs with some languages (an iPhone lists
    /// locales: `pt` has `BR`, `PT`, `AO`, not `US`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language_regions: Option<Vec<RegionalLanguageRegions>>,
    /// IANA time zones the device takes.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zones: Option<Vec<String>>,
}

impl RegionalSupport {
    /// Whether no list is present.
    pub fn is_empty(&self) -> bool {
        self.languages.is_none()
            && self.regions.is_none()
            && self.language_regions.is_none()
            && self.time_zones.is_none()
    }
}

/// The regions one language pairs with on the device. `language` carries its script (`pt`,
/// `zh-Hans`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalLanguageRegions {
    pub language: String,
    pub regions: Vec<String>,
}

/// What the platform can do, so a client offers only that.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalCapabilities {
    pub platform: RegionalPlatform,
    /// iOS keeps the region apart from the language; Android takes it from the first language.
    pub region_is_independent: bool,
    /// The time modes this device takes, `automatic` first.
    pub time_modes: Vec<RegionalTimeMode>,
    /// The fields whose change restarts the home screen (iOS: apps read them at launch).
    pub home_screen_restart_fields: Vec<RegionalField>,
    /// The fields whose change reopens the app under test.
    pub application_relaunch_fields: Vec<RegionalField>,
    /// What this device lists to choose from; `None` when it does not say (a client then offers
    /// every value).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub supported: Option<RegionalSupport>,
    /// The fields the device shows but Trail cannot change (iOS ignores a time zone written to a
    /// physical device). A client shows them as values and offers no choice; a change that
    /// touches one is refused before any write.
    pub read_only_fields: Vec<RegionalField>,
}

impl RegionalCapabilities {
    fn plain(platform: RegionalPlatform, region_is_independent: bool, time_modes: &[RegionalTimeMode]) -> Self {
        Self {
            platform,
            region_is_independent,
            time_modes: time_modes.to_vec(),
            home_screen_restart_fields: Vec::new(),
            application_relaunch_fields: Vec::new(),
            supported: None,
            read_only_fields: Vec::new(),
        }
    }

    /// These capabilities with the lists the device itself offers.
    pub fn with(&self, supported: Option<RegionalSupport>) -> Self {
        Self { supported, ..self.clone() }
    }

    /// An app has no home screen to restart. The launch locale is one language
    /// and region pair. Reopening the app changes it without replacing the target.
    pub fn ios_instance() -> Self {
        Self {
            application_relaunch_fields: vec![RegionalField::Languages],
            supported: Some(RegionalSupport {
                languages: Some(vec!["en-US".into(), "pt-BR".into()]),
                ..Default::default()
            }),
            ..Self::plain(
                RegionalPlatform::IosInstance,
                false,
                &[RegionalTimeMode::Automatic, RegionalTimeMode::Application],
            )
        }
    }

    pub fn android_instance() -> Self {
        Self {
            application_relaunch_fields: vec![RegionalField::Languages],
            ..Self::plain(
                RegionalPlatform::AndroidInstance,
                false,
                &[RegionalTimeMode::Automatic, RegionalTimeMode::Manual],
            )
        }
    }

    /// iOS without the in-app time (until its hooks ship).
    pub fn ios_simulator() -> Self {
        use RegionalField::{ApplicationTime, Languages, Region, TimeZone};
        Self {
            home_screen_restart_fields: vec![Languages, Region, TimeZone],
            application_relaunch_fields: vec![Languages, Region, TimeZone, ApplicationTime],
            ..Self::plain(
                RegionalPlatform::IosSimulator,
                true,
                &[RegionalTimeMode::Automatic, RegionalTimeMode::StatusBar],
            )
        }
    }

    /// A physical iPhone, over lockdown (probed on iOS 27.3): a language change restarts
    /// SpringBoard about 5 s later (apps end, the toolbox reopens the one under test); a region
    /// change reaches the system and apps at once; the clock is the network's and the device
    /// takes one language through lockdown. The time zone is read only: lockdown answers a
    /// `TimeZone` write with success and iOS 27 ignores it in every case (checked live).
    pub fn ios_device() -> Self {
        Self {
            home_screen_restart_fields: vec![RegionalField::Languages],
            application_relaunch_fields: vec![RegionalField::Languages],
            read_only_fields: vec![RegionalField::TimeZone],
            ..Self::plain(RegionalPlatform::IosDevice, true, &[RegionalTimeMode::Automatic])
        }
    }

    pub fn android_emulator() -> Self {
        Self::plain(RegionalPlatform::AndroidEmulator, false, &[RegionalTimeMode::Automatic, RegionalTimeMode::Manual])
    }

    /// Manual time like the emulator's: the shell sets a physical device's clock without root
    /// (`cmd alarm set-time`, live on a moto g54, Android 15). A device that refuses it fails the
    /// change with the shell's answer and is put back on network time.
    pub fn android_device() -> Self {
        Self::plain(RegionalPlatform::AndroidDevice, false, &[RegionalTimeMode::Automatic, RegionalTimeMode::Manual])
    }
}

/// The device's language, region, time zone and time, as read from the device.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalSettings {
    /// Preferred languages, BCP 47, in order ("pt-BR", "en-US").
    pub languages: Vec<String>,
    /// ISO 3166-1 region ("BR"). Android: the region of the first language, or `None` when it has
    /// none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    pub time_zone: RegionalTimeZone,
    /// The IANA time zone in effect now (the automatic one resolved).
    pub effective_time_zone: String,
    pub clock: RegionalClock,
    /// The device's current time as its apps see it without a custom time.
    #[serde(with = "dates")]
    pub device_time: SystemTime,
    pub capabilities: RegionalCapabilities,
}

/// One request: only the fields set change, together, as one mutation (one restart at most).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalChanges {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub languages: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<RegionalTimeZone>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clock: Option<RegionalClock>,
}

impl RegionalChanges {
    pub fn is_empty(&self) -> bool {
        self.languages.is_none() && self.region.is_none() && self.time_zone.is_none() && self.clock.is_none()
    }

    /// The fields this change set actually changes on a device in `current`.
    pub fn fields(&self, current: &RegionalSettings) -> HashSet<RegionalField> {
        let mut fields = HashSet::new();
        if self.languages.as_ref().is_some_and(|languages| *languages != current.languages) {
            fields.insert(RegionalField::Languages);
        }
        if self.region.is_some() && self.region != current.region {
            fields.insert(RegionalField::Region);
        }
        if self.time_zone.as_ref().is_some_and(|zone| *zone != current.time_zone) {
            fields.insert(RegionalField::TimeZone);
        }
        if self.clock.is_some_and(|clock| {
            clock != current.clock
                && (clock.mode == RegionalTimeMode::Application || current.clock.mode == RegionalTimeMode::Application)
        }) {
            fields.insert(RegionalField::ApplicationTime);
        }
        fields
    }
}

/// What applying a change does to the device beyond the setting itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalEffect {
    /// iOS: SpringBoard restarts so the home screen and system UI take the change.
    pub restarts_home_screen: bool,
    /// The app under test reopens (when it was open) so it reads the change.
    pub relaunches_application: bool,
}

impl RegionalEffect {
    pub const IMMEDIATE: Self = Self { restarts_home_screen: false, relaunches_application: false };

    pub fn is_immediate(self) -> bool {
        self == Self::IMMEDIATE
    }

    /// The effect of `changes` on a device in `current`, with a change already in place counting
    /// for nothing: the changed fields against the platform's tables
    /// (`home_screen_restart_fields` / `application_relaunch_fields`).
    pub fn predict(current: &RegionalSettings, changes: &RegionalChanges) -> Self {
        let fields = changes.fields(current);
        let touches = |table: &[RegionalField]| table.iter().any(|field| fields.contains(field));
        Self {
            restarts_home_screen: touches(&current.capabilities.home_screen_restart_fields),
            relaunches_application: touches(&current.capabilities.application_relaunch_fields),
        }
    }
}

/// What a provider actually did while applying (the app reopens only when it was open).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalApplyReceipt {
    pub restarted_home_screen: bool,
    #[serde(rename = "relaunchedApplicationID", skip_serializing_if = "Option::is_none")]
    pub relaunched_application_id: Option<String>,
}

impl RegionalApplyReceipt {
    pub const IMMEDIATE: Self = Self { restarted_home_screen: false, relaunched_application_id: None };
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalSettingsResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub settings: RegionalSettings,
}

/// A change set checked against the device and not applied.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalPreviewResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    /// The device as it is.
    pub settings: RegionalSettings,
    /// The changes that differ from the device (empty: applying changes nothing).
    pub pending: RegionalChanges,
    pub effect: RegionalEffect,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalMutationResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    /// Read back from the device after applying.
    pub settings: RegionalSettings,
    /// The changes that differed from the device and were applied (empty: nothing was).
    pub pending: RegionalChanges,
    /// The effect predicted before applying; `receipt` says what happened.
    pub effect: RegionalEffect,
    pub receipt: RegionalApplyReceipt,
}
