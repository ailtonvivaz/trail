//! A capability of a Simulator's guest as a person testing an app would name it (Photos, push,
//! widgets), and which of them a slim device runs.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fmt;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::{Capabilities, DeviceId, TrailError, TrailErrorCode, TrailResult};

/// The identifier is the stable key everywhere (config, state, the typed error, the String Catalog),
/// so it never carries user-facing text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct SimulatorFeatureId {
    pub raw_value: String,
}

impl SimulatorFeatureId {
    pub fn new(raw_value: impl Into<String>) -> Self {
        Self {
            raw_value: raw_value.into(),
        }
    }

    pub fn as_str(&self) -> &str {
        &self.raw_value
    }
}

impl fmt::Display for SimulatorFeatureId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.raw_value)
    }
}

/// One feature of the catalog, as the surfaces see it. The labels are opaque to them; they carry
/// them so a report or a Capture stamp can be raw.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorFeature {
    pub id: SimulatorFeatureId,
    /// Organization only; it never takes part in resolution.
    pub group: String,
    /// Features that must stay on whenever this one is on, because this one's jobs talk to theirs.
    #[serde(default)]
    pub requires: Vec<SimulatorFeatureId>,
    /// The feature's closure: every launchd label that has to be loaded for it to work.
    pub labels: Vec<String>,
    /// Never shown and never turned on while Trail slims a device: nothing an app can reach, or
    /// nothing that can happen on a Simulator on its own.
    #[serde(default)]
    pub hidden: bool,
    /// Whether an app that does not declare this feature provably does not use it. False where Apple
    /// offers a way in without declaring anything (the photo and contact pickers, a web view,
    /// StoreKit).
    #[serde(default)]
    pub absence_proves: bool,
    /// The device's own rather than the app's, such as the wallpaper.
    #[serde(rename = "device", default)]
    pub is_device_feature: bool,
}

string_enum! {
    /// How a device came to be slim, which decides what counts as proof.
    pub enum SimulatorProfilePhase {
        /// Trail wrote the override store and booted the device.
        Boot = "boot",
        /// Trail unloaded jobs in a device that was already running, writing nothing.
        Live = "live",
    }
}

string_enum! {
    pub enum SimulatorProfileCondition {
        Stock = "stock",
        Slim = "slim",
        /// The slim boot is done and the store is being put back.
        Undoing = "undoing",
        /// Trail asked and the guest did not obey. Never reported as slim.
        Ineffective = "ineffective",
        UnsupportedRuntime = "unsupported-runtime",
        /// The store holds entries that did not come from Trail; Trail reports and does not touch.
        ForeignOverrides = "foreign-overrides",
    }
}

/// A feature someone turned on for a device, and what made them.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorFeatureEnablement {
    pub feature: SimulatorFeatureId,
    /// What the person was doing when they turned it on: an action name, or an app's bundle id.
    pub reason: String,
    #[serde(with = "crate::dates")]
    pub decided_at: OffsetDateTime,
}

impl SimulatorFeatureEnablement {
    pub fn new(feature: SimulatorFeatureId, reason: impl Into<String>) -> Self {
        Self {
            feature,
            reason: reason.into(),
            decided_at: OffsetDateTime::now_utc(),
        }
    }
}

/// What one device's profile actually is, measured against the guest, never against the file Trail
/// wrote.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorProfileState {
    pub condition: SimulatorProfileCondition,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<SimulatorProfilePhase>,
    pub desired_disabled: Vec<String>,
    /// Labels proved off: disabled in the guest's own view, or unloaded, depending on the phase.
    pub effective_disabled: Vec<String>,
    /// Labels Trail asked to disable that the guest did not honor.
    pub lost: Vec<String>,
    /// Labels that are disabled and still have a PID, after the retries.
    pub running_but_disabled: Vec<String>,
    /// Labels of the profile that this runtime build has no job for: ignored, and reported.
    pub missing_in_runtime: Vec<String>,
    /// Features this person turned back on for this device, with what made them.
    pub live_enabled_features: Vec<SimulatorFeatureEnablement>,
    pub catalog_version: i64,
    pub runtime_build: String,
}

impl SimulatorProfileState {
    /// A state with nothing disabled or measured.
    pub fn new(condition: SimulatorProfileCondition) -> Self {
        Self {
            condition,
            phase: None,
            desired_disabled: Vec::new(),
            effective_disabled: Vec::new(),
            lost: Vec::new(),
            running_but_disabled: Vec::new(),
            missing_in_runtime: Vec::new(),
            live_enabled_features: Vec::new(),
            catalog_version: 0,
            runtime_build: String::new(),
        }
    }

    /// The answer for a platform this mechanism does not cover. Android says it out loud rather than
    /// leaving the field empty, so the asymmetry is visible wherever a profile is shown.
    pub fn unmanaged() -> Self {
        Self::new(SimulatorProfileCondition::Stock)
    }

    pub fn with_live_enabled_features(&self, features: Vec<SimulatorFeatureEnablement>) -> Self {
        Self {
            live_enabled_features: features,
            ..self.clone()
        }
    }
}

/// Why Trail is telling someone that a feature is off.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum SimulatorFeatureNoticeOrigin {
    /// An action they asked for needs the feature, and did not run.
    #[serde(rename = "action")]
    Action {
        #[serde(rename = "_0")]
        name: String,
    },
    /// An app they installed or launched looks like it uses the feature.
    #[serde(rename = "application")]
    Application {
        #[serde(rename = "bundleID")]
        bundle_id: String,
        evidence: String,
    },
}

impl SimulatorFeatureNoticeOrigin {
    pub fn kind(&self) -> &'static str {
        match self {
            Self::Action { .. } => "action",
            Self::Application { .. } => "application",
        }
    }
}

/// Something Trail noticed and wants the person to decide about. Trail never acts on one by itself:
/// a notice is an offer, and it stays until they answer it or it stops being true.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorFeatureNotice {
    pub feature: SimulatorFeatureId,
    pub origin: SimulatorFeatureNoticeOrigin,
    #[serde(with = "crate::dates")]
    pub raised_at: OffsetDateTime,
}

impl SimulatorFeatureNotice {
    pub fn new(feature: SimulatorFeatureId, origin: SimulatorFeatureNoticeOrigin) -> Self {
        Self {
            feature,
            origin,
            raised_at: OffsetDateTime::now_utc(),
        }
    }
}

/// What one device's profile should be, after the global config and the device's own say.
///
/// A slim device runs with every feature of the catalog off except the ones turned on: there is no
/// preset, only "all off", "all on", or the person's own choice feature by feature.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorProfileSettings {
    pub is_slim_enabled: bool,
    /// Features the person turned on for this device; they survive the next boot.
    pub enabled_features: BTreeSet<SimulatorFeatureId>,
    pub disabled_features: BTreeSet<SimulatorFeatureId>,
    /// Advanced escape hatch: labels that stay loaded whatever the features say.
    pub keep_labels: BTreeSet<String>,
    pub enablement_reasons: Vec<SimulatorFeatureEnablement>,
}

impl SimulatorProfileSettings {
    /// The wallpaper feature, which also decides the picker's gallery.
    pub const WALLPAPER_FEATURE: &'static str = "wallpaper";

    pub fn off() -> Self {
        Self::default()
    }

    /// Whether the wallpaper picker's gallery keeps running: it goes with the wallpaper feature (one
    /// switch). Off, Trail terminates the wallpaper extensions that only fill the gallery; it writes
    /// nothing either way.
    pub fn keeps_wallpaper_gallery(&self) -> bool {
        !self.is_slim_enabled
            || self
                .enabled_features
                .contains(&SimulatorFeatureId::new(Self::WALLPAPER_FEATURE))
    }
}

/// What one device overrides of the global profile. An absent value inherits.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SimulatorProfileDeviceConfig {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_slim_enabled: Option<bool>,
    pub enabled_features: BTreeSet<SimulatorFeatureId>,
    pub disabled_features: BTreeSet<SimulatorFeatureId>,
    pub keep_labels: BTreeSet<String>,
    pub enablement_reasons: Vec<SimulatorFeatureEnablement>,
    pub notices: Vec<SimulatorFeatureNotice>,
}

impl SimulatorProfileDeviceConfig {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// Everything Trail remembers about how it should run Simulators. The default is slim, with no
/// device saying otherwise.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SimulatorProfileConfig {
    pub is_slim_enabled: bool,
    pub enabled_features: BTreeSet<SimulatorFeatureId>,
    pub disabled_features: BTreeSet<SimulatorFeatureId>,
    pub keep_labels: BTreeSet<String>,
    pub devices: BTreeMap<String, SimulatorProfileDeviceConfig>,
}

impl Default for SimulatorProfileConfig {
    fn default() -> Self {
        Self {
            is_slim_enabled: true,
            enabled_features: BTreeSet::new(),
            disabled_features: BTreeSet::new(),
            keep_labels: BTreeSet::new(),
            devices: BTreeMap::new(),
        }
    }
}

impl SimulatorProfileConfig {
    /// Nothing slimmed: what a Trail that cannot remember its choices does.
    pub fn stock() -> Self {
        Self {
            is_slim_enabled: false,
            ..Self::default()
        }
    }

    /// What should happen on one device: its own say wins over the global one, feature by feature.
    pub fn settings(&self, udid: &str) -> SimulatorProfileSettings {
        let device = self.devices.get(udid).cloned().unwrap_or_default();
        let mut enabled = self.enabled_features.clone();
        enabled.extend(device.enabled_features.iter().cloned());
        // A feature the person turned on for this device is on, whatever a disable says.
        let mut disabled = self.disabled_features.clone();
        disabled.extend(device.disabled_features);
        disabled.retain(|feature| !device.enabled_features.contains(feature));
        let mut keep = self.keep_labels.clone();
        keep.extend(device.keep_labels);
        SimulatorProfileSettings {
            is_slim_enabled: device.is_slim_enabled.unwrap_or(self.is_slim_enabled),
            enabled_features: enabled,
            disabled_features: disabled,
            keep_labels: keep,
            enablement_reasons: device.enablement_reasons,
        }
    }
}

/// Where the profile config lives, as every consumer sees it.
///
/// One owner, one document, the same answers for the CLI, the MCP and the Desktop. The iOS provider
/// reads it at boot; the surfaces read and change it.
#[async_trait]
pub trait SimulatorProfileConfiguring: Send + Sync {
    async fn configuration(&self) -> SimulatorProfileConfig;

    async fn settings(&self, udid: &str) -> SimulatorProfileSettings;

    /// Turns a feature on or off for one device, remembering what made the person do it.
    async fn set_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings>;

    /// Turns slimming on or off, globally when `udid` is `None`.
    async fn set_slim(
        &self,
        enabled: bool,
        udid: Option<&str>,
    ) -> TrailResult<SimulatorProfileConfig>;

    /// Replaces a device's whole choice at once: slim or not, and exactly which features are on.
    /// "All on" and "all off" are this, and so is the first feature turned off on a stock device.
    async fn set_device_features(
        &self,
        slim: bool,
        enabled: BTreeSet<SimulatorFeatureId>,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings>;

    /// Forgets every device-level choice: the device goes back to the global profile.
    async fn reset_device(&self, udid: &str) -> TrailResult<SimulatorProfileSettings>;

    async fn notices(&self, udid: &str) -> Vec<SimulatorFeatureNotice>;

    /// Records something the person should decide about. A notice for a feature already noticed is
    /// not raised twice.
    async fn raise_notice(&self, notice: SimulatorFeatureNotice, udid: &str) -> TrailResult<()>;

    async fn clear_notice(&self, feature: &SimulatorFeatureId, udid: &str) -> TrailResult<()>;
}

/// A profile config nothing can change: the answer for a host with no store, and for tests that are
/// not about the config. With no store there is nowhere to keep what a slim boot must undo, so it
/// leaves Simulators stock unless told otherwise.
pub struct StaticSimulatorProfileConfiguration {
    config: SimulatorProfileConfig,
}

impl Default for StaticSimulatorProfileConfiguration {
    fn default() -> Self {
        Self::new(SimulatorProfileConfig::stock())
    }
}

impl StaticSimulatorProfileConfiguration {
    pub fn new(config: SimulatorProfileConfig) -> Self {
        Self { config }
    }

    fn read_only() -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This Trail has no Simulator profile store to change.",
        )
    }
}

#[async_trait]
impl SimulatorProfileConfiguring for StaticSimulatorProfileConfiguration {
    async fn configuration(&self) -> SimulatorProfileConfig {
        self.config.clone()
    }

    async fn settings(&self, udid: &str) -> SimulatorProfileSettings {
        self.config.settings(udid)
    }

    async fn set_feature(
        &self,
        _: SimulatorFeatureId,
        _: bool,
        _: &str,
        _: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        Err(Self::read_only())
    }

    async fn set_slim(&self, _: bool, _: Option<&str>) -> TrailResult<SimulatorProfileConfig> {
        Err(Self::read_only())
    }

    async fn set_device_features(
        &self,
        _: bool,
        _: BTreeSet<SimulatorFeatureId>,
        _: &str,
        _: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        Err(Self::read_only())
    }

    async fn reset_device(&self, _: &str) -> TrailResult<SimulatorProfileSettings> {
        Err(Self::read_only())
    }

    async fn notices(&self, _: &str) -> Vec<SimulatorFeatureNotice> {
        Vec::new()
    }

    async fn raise_notice(&self, _: SimulatorFeatureNotice, _: &str) -> TrailResult<()> {
        Ok(())
    }

    async fn clear_notice(&self, _: &SimulatorFeatureId, _: &str) -> TrailResult<()> {
        Ok(())
    }
}

/// One guest process, as the host kernel accounts for it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorProcessEntry {
    pub pid: i32,
    pub name: String,
    pub physical_footprint_bytes: u64,
}

/// What one Simulator is costing the host, and how loaded the host is.
///
/// A device that is not booted has no tree: `process_count` is `None` rather than zero, because zero
/// would read as a Simulator that costs nothing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorProfileMeasurement {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub process_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub physical_footprint_bytes: Option<u64>,
    pub heaviest: Vec<SimulatorProcessEntry>,
    pub host_load_average_1m: f64,
    pub host_swap_used_bytes: u64,
}

impl SimulatorProfileMeasurement {
    pub fn is_booted(&self) -> bool {
        self.process_count.is_some()
    }
}

/// The catalog as a surface shows it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorProfileCatalogSummary {
    pub version: i64,
    pub validated_runtime_builds: Vec<String>,
    /// In the catalog's own order: most likely used by an app first. Hidden ones included.
    pub features: Vec<SimulatorFeature>,
}

impl SimulatorProfileCatalogSummary {
    /// What a surface lists: everything but the hidden features.
    pub fn listed_features(&self) -> Vec<SimulatorFeature> {
        self.features
            .iter()
            .filter(|feature| !feature.hidden)
            .cloned()
            .collect()
    }
}

/// A guest feature an app looks like it uses, and what in the app says so.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorAppFeatureEvidence {
    pub feature: SimulatorFeatureId,
    /// The entitlement, Info.plist key or extension point the guess came from, verbatim.
    pub evidence: String,
}

string_enum! {
    /// Something the person asked Trail to do to a Simulator's home screen layout.
    ///
    /// The layout lives in SpringBoard's own files, which it rewrites from memory when it stops, so a
    /// change can only land while the device is down: it waits for the next boot Trail does. Trail
    /// never restarts a Simulator to apply one.
    pub enum SimulatorHomeLayoutChange {
        /// Takes Apple's widgets off the home screen and the Today view; apps, folders and other
        /// apps' widgets stay. A copy of the layout is kept first.
        ClearAppleWidgets = "clear_apple_widgets",
        /// Puts back the layout copied before the widgets were cleared.
        Restore = "restore",
    }
}

/// What Trail knows about one Simulator's home screen layout.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorHomeLayoutStatus {
    /// Apple widgets on the home screen and Today view; `None` before the first boot writes a layout.
    pub apple_widgets: Option<i64>,
    /// The change waiting for the next boot Trail does, if any.
    pub pending: Option<SimulatorHomeLayoutChange>,
    /// Whether a copy of the layout from before a clear exists to put back.
    pub can_restore: bool,
    /// What Apple's widget extensions hold right now, measured on the running guest; `None` while the
    /// device is down. One extension serves every widget of its app, so this is not per widget.
    pub apple_widgets_footprint_bytes: Option<u64>,
}

/// What a platform can do about a Simulator profile, as the daemon asks for it.
///
/// Only the iOS Simulator implements this. A platform without it reports `stock` out loud rather than
/// leaving the field empty, so the asymmetry is visible wherever a profile is shown.
#[async_trait]
pub trait SimulatorProfileOperating: Capabilities {
    async fn simulator_profile_catalog(&self) -> Option<SimulatorProfileCatalogSummary>;

    /// The profile this device is running, or `None` when Trail has not touched it in this daemon.
    async fn simulator_profile_state(&self, device_id: &DeviceId) -> Option<SimulatorProfileState>;

    /// Unloads the profile's jobs in a device that is already up, writing nothing to it.
    async fn slim_running_simulator(
        &self,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorProfileState>;

    /// Turns one feature on or off in the running guest, and remembers it for this device.
    async fn set_simulator_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorProfileState>;

    /// Loads everything back into the running guest, for this session.
    async fn restore_simulator_stock(
        &self,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorProfileState>;

    async fn measure_simulator(
        &self,
        device_id: &DeviceId,
        top_count: usize,
    ) -> Option<SimulatorProfileMeasurement>;

    /// The device's home screen layout: Apple widgets on it, and any change waiting for a boot.
    async fn simulator_home_layout(
        &self,
        device_id: &DeviceId,
    ) -> Option<SimulatorHomeLayoutStatus>;

    /// Records a layout change for the next boot Trail does. Only ever because the person asked.
    async fn request_simulator_home_layout_change(
        &self,
        change: SimulatorHomeLayoutChange,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorHomeLayoutStatus>;

    /// Takes back a layout change that has not reached a boot yet.
    async fn cancel_simulator_home_layout_change(
        &self,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorHomeLayoutStatus>;

    /// Turns every listed feature on or off at once, live when the device runs.
    async fn set_all_simulator_features(
        &self,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SimulatorProfileState>>;

    /// What an installed app's bundle declares about the guest features it uses.
    async fn simulator_app_feature_evidence(
        &self,
        bundle_id: &str,
        device_id: &DeviceId,
    ) -> TrailResult<Vec<SimulatorAppFeatureEvidence>>;

    /// Host process ids of the guest jobs the device's profile keeps off that are alive right now. A
    /// job's exit is an event the daemon watches instead of reading on a timer. Empty where there is
    /// nothing to watch.
    async fn simulator_profile_process_ids(&self, _device_id: &DeviceId) -> HashSet<i32> {
        HashSet::new()
    }
}
