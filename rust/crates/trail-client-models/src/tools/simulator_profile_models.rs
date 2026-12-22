//! How Trail runs iOS Simulators, as every surface reads and changes it.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use crate::{Timestamp, TrailClientError, wire_timestamp};

crate::wire_enum! {
    /// What a device's profile actually is, measured against the guest.
    TrailSimulatorProfileCondition {
        Stock => "stock",
        Slim => "slim",
        Undoing => "undoing",
        Ineffective => "ineffective",
        UnsupportedRuntime => "unsupported-runtime",
        ForeignOverrides => "foreign-overrides",
    }
}

crate::wire_enum! {
    TrailSimulatorProfilePhase {
        Boot => "boot",
        Live => "live",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorFeature {
    pub id: String,
    pub group: String,
    pub requires: Vec<String>,
    pub labels: Vec<String>,
    /// Never listed and never turned on.
    pub hidden: bool,
    /// Whether an app that does not declare this feature provably does not use it.
    #[serde(rename = "absenceProves")]
    pub absence_proves: bool,
    /// The device's own rather than the app's, such as the wallpaper.
    #[serde(rename = "isDeviceFeature")]
    pub is_device_feature: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorProfileCatalog {
    pub version: i64,
    #[serde(rename = "validatedRuntimeBuilds")]
    pub validated_runtime_builds: Vec<String>,
    /// In the catalog's order: most likely used by an app first. Hidden ones included.
    pub features: Vec<TrailSimulatorFeature>,
}

impl TrailSimulatorProfileCatalog {
    pub fn feature(&self, id: &str) -> Option<&TrailSimulatorFeature> {
        self.features.iter().find(|feature| feature.id == id)
    }

    /// What a surface lists, in order.
    pub fn listed_features(&self) -> Vec<&TrailSimulatorFeature> {
        self.features
            .iter()
            .filter(|feature| !feature.hidden)
            .collect()
    }
}

crate::wire_enum! {
    /// Where one feature stands for one app, decided by what the app's bundle declares.
    TrailSimulatorFeatureUse {
        /// The bundle declares it.
        Uses => "uses",
        /// Nothing in the bundle says either way.
        MayUse => "mayUse",
        /// The app would have to declare it to use it, and does not.
        DoesNotUse => "doesNotUse",
        /// The device's own, not the app's.
        Device => "device",
    }
}

impl TrailSimulatorFeatureUse {
    pub fn of(feature: &TrailSimulatorFeature, declared: &BTreeSet<String>) -> Self {
        if feature.is_device_feature {
            return Self::Device;
        }
        if declared.contains(&feature.id) {
            return Self::Uses;
        }
        if feature.absence_proves {
            Self::DoesNotUse
        } else {
            Self::MayUse
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorApplicationFeatureEvidence {
    pub feature: String,
    /// The entitlement, Info.plist key or extension point, verbatim.
    pub evidence: String,
}

/// What an installed app's bundle declares about the guest features it uses.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorApplicationFeatures {
    #[serde(rename = "bundleID")]
    pub bundle_id: String,
    pub features: Vec<TrailSimulatorApplicationFeatureEvidence>,
}

impl TrailSimulatorApplicationFeatures {
    pub fn declared_features(&self) -> BTreeSet<String> {
        self.features
            .iter()
            .map(|evidence| evidence.feature.clone())
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorFeatureEnablement {
    pub feature: String,
    pub reason: String,
    #[serde(rename = "decidedAt")]
    pub decided_at: Timestamp,
}

crate::wire_enum! {
    TrailSimulatorFeatureNoticeOrigin {
        Action => "action",
        Application => "application",
    }
}

/// Something Trail noticed and wants the person to decide about.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorFeatureNotice {
    pub feature: String,
    pub origin: TrailSimulatorFeatureNoticeOrigin,
    #[serde(rename = "bundleID", skip_serializing_if = "Option::is_none")]
    pub bundle_id: Option<String>,
    /// The action that did not run, or what in the app says it needs this.
    pub evidence: String,
    #[serde(rename = "raisedAt")]
    pub raised_at: Timestamp,
}

/// A slim device runs with every feature off except `enabled_features`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorProfileSettings {
    #[serde(rename = "slimEnabled")]
    pub slim_enabled: bool,
    #[serde(rename = "enabledFeatures")]
    pub enabled_features: Vec<String>,
    #[serde(rename = "disabledFeatures")]
    pub disabled_features: Vec<String>,
    #[serde(rename = "keepLabels")]
    pub keep_labels: Vec<String>,
}

impl TrailSimulatorProfileSettings {
    /// Whether one feature runs on this device, as the person chose it.
    pub fn is_on(&self, feature: &TrailSimulatorFeature) -> bool {
        if !self.slim_enabled {
            return true;
        }
        if feature.hidden {
            return false;
        }
        self.enabled_features.contains(&feature.id) && !self.disabled_features.contains(&feature.id)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorProfileState {
    pub condition: TrailSimulatorProfileCondition,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<TrailSimulatorProfilePhase>,
    #[serde(rename = "desiredDisabled")]
    pub desired_disabled: Vec<String>,
    #[serde(rename = "effectiveDisabled")]
    pub effective_disabled: Vec<String>,
    pub lost: Vec<String>,
    #[serde(rename = "runningButDisabled")]
    pub running_but_disabled: Vec<String>,
    #[serde(rename = "missingInRuntime")]
    pub missing_in_runtime: Vec<String>,
    #[serde(rename = "liveEnabledFeatures")]
    pub live_enabled_features: Vec<TrailSimulatorFeatureEnablement>,
    #[serde(rename = "catalogVersion")]
    pub catalog_version: i64,
    #[serde(rename = "runtimeBuild")]
    pub runtime_build: String,
}

/// The profile as a surface reads it: the global switch, and one device when asked about one.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorProfile {
    #[serde(rename = "slimEnabled")]
    pub slim_enabled: bool,
    #[serde(rename = "deviceID", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settings: Option<TrailSimulatorProfileSettings>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state: Option<TrailSimulatorProfileState>,
    pub notices: Vec<TrailSimulatorFeatureNotice>,
    /// The device's home screen layout, when Trail can read one.
    #[serde(rename = "homeLayout", skip_serializing_if = "Option::is_none")]
    pub home_layout: Option<TrailSimulatorHomeLayout>,
    /// What one app declares, when the read named one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<TrailSimulatorApplicationFeatures>,
}

crate::wire_enum! {
    /// A change to the home screen layout, waiting for the next boot Trail does.
    TrailSimulatorHomeLayoutChange {
        ClearAppleWidgets => "clear_apple_widgets",
        Restore => "restore",
    }
}

/// Apple widgets on a Simulator's home screen, and what the person asked to do about them.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorHomeLayout {
    /// Absent before the device's first boot has written a layout.
    #[serde(rename = "appleWidgets", skip_serializing_if = "Option::is_none")]
    pub apple_widgets: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending: Option<TrailSimulatorHomeLayoutChange>,
    #[serde(rename = "canRestore")]
    pub can_restore: bool,
    /// What Apple's widget extensions hold right now; absent while the device is down.
    #[serde(
        rename = "appleWidgetsFootprintBytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub apple_widgets_footprint_bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorProcess {
    pub pid: i64,
    pub name: String,
    #[serde(rename = "physicalFootprintBytes")]
    pub physical_footprint_bytes: u64,
}

/// What one Simulator costs the host right now, and how loaded the host is.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailSimulatorMeasurement {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub booted: bool,
    #[serde(rename = "processCount", skip_serializing_if = "Option::is_none")]
    pub process_count: Option<i64>,
    #[serde(
        rename = "physicalFootprintBytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub physical_footprint_bytes: Option<u64>,
    pub heaviest: Vec<TrailSimulatorProcess>,
    #[serde(rename = "hostLoadAverage1m", serialize_with = "crate::numbers")]
    pub host_load_average_1m: f64,
    #[serde(rename = "hostSwapUsedBytes")]
    pub host_swap_used_bytes: u64,
}

/// One change to a Simulator profile. Every one of them carries a person's decision: Trail does
/// not turn a service on by itself.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TrailSimulatorProfileChange {
    /// Turns slimming on or off. Without a device, globally.
    SetSlim { enabled: bool },
    /// Loads a feature's jobs in the running guest, and remembers it for this device.
    EnableFeature { feature: String, reason: String },
    /// Unloads a feature's jobs, and remembers it for this device.
    DisableFeature { feature: String, reason: String },
    /// Unloads the profile's jobs in a device already up, writing nothing to it.
    SlimNow,
    /// Loads everything back, for this session.
    RestoreStock,
    /// Forgets this device's own choices; it follows the global profile again.
    ResetDevice,
    /// Takes Apple's widgets off the home screen at the next boot Trail does, keeping a copy.
    ClearAppleWidgets,
    /// Puts back the home screen from before the widgets were cleared, at the next boot.
    RestoreHomeLayout,
    /// Takes back a home screen change that has not reached a boot yet.
    CancelHomeLayoutChange,
    /// Every listed feature on, or every one off; hidden ones stay off.
    SetAll { enabled: bool, reason: String },
}

// Reading the wire.

impl TrailSimulatorProfileChange {
    /// The body that makes this change. Without a device it applies globally.
    pub fn request(
        &self,
        device_id: Option<String>,
        client_kind: trail_api::ClientKind,
        client_instance_id: impl Into<String>,
    ) -> trail_api::SimulatorProfileChangeRequest {
        use trail_api::SimulatorProfileChangeOperation as Operation;
        let mut request = trail_api::SimulatorProfileChangeRequest {
            device_id,
            client_kind,
            client_instance_id: client_instance_id.into(),
            operation: Operation::SlimNow,
            feature: None,
            slim_enabled: None,
            reason: None,
        };
        request.operation = match self {
            Self::SetSlim { enabled } => {
                request.slim_enabled = Some(*enabled);
                Operation::SetSlim
            }
            Self::EnableFeature { feature, reason } => {
                request.feature = Some(feature.clone());
                request.reason = Some(reason.clone());
                Operation::EnableFeature
            }
            Self::DisableFeature { feature, reason } => {
                request.feature = Some(feature.clone());
                request.reason = Some(reason.clone());
                Operation::DisableFeature
            }
            Self::SlimNow => Operation::SlimNow,
            Self::RestoreStock => Operation::RestoreStock,
            Self::ResetDevice => Operation::ResetDevice,
            Self::ClearAppleWidgets => Operation::ClearAppleWidgets,
            Self::RestoreHomeLayout => Operation::RestoreHomeLayout,
            Self::CancelHomeLayoutChange => Operation::CancelHomeLayoutChange,
            Self::SetAll { enabled, reason } => {
                request.reason = Some(reason.clone());
                if *enabled {
                    Operation::EnableAll
                } else {
                    Operation::DisableAll
                }
            }
        };
        request
    }
}

/// A byte count is never negative.
fn bytes(value: i64) -> u64 {
    u64::try_from(value).unwrap_or(0)
}

impl From<trail_api::SimulatorProfileCatalogResponse> for TrailSimulatorProfileCatalog {
    fn from(source: trail_api::SimulatorProfileCatalogResponse) -> Self {
        Self {
            version: source.version,
            validated_runtime_builds: source.validated_runtime_builds,
            features: source
                .features
                .into_iter()
                .map(|feature| TrailSimulatorFeature {
                    id: feature.id,
                    group: feature.group,
                    requires: feature.requires,
                    labels: feature.labels,
                    hidden: feature.hidden,
                    absence_proves: feature.absence_proves,
                    is_device_feature: feature.device,
                })
                .collect(),
        }
    }
}

impl From<trail_api::SimulatorProfileSettings> for TrailSimulatorProfileSettings {
    fn from(source: trail_api::SimulatorProfileSettings) -> Self {
        Self {
            slim_enabled: source.slim_enabled,
            enabled_features: source.enabled_features,
            disabled_features: source.disabled_features,
            keep_labels: source.keep_labels,
        }
    }
}

impl TryFrom<trail_api::SimulatorProfileState> for TrailSimulatorProfileState {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SimulatorProfileState) -> Result<Self, TrailClientError> {
        use trail_api::SimulatorProfileCondition as Condition;
        Ok(Self {
            condition: match source.condition {
                Condition::Stock => TrailSimulatorProfileCondition::Stock,
                Condition::Slim => TrailSimulatorProfileCondition::Slim,
                Condition::Undoing => TrailSimulatorProfileCondition::Undoing,
                Condition::Ineffective => TrailSimulatorProfileCondition::Ineffective,
                Condition::UnsupportedRuntime => TrailSimulatorProfileCondition::UnsupportedRuntime,
                Condition::ForeignOverrides => TrailSimulatorProfileCondition::ForeignOverrides,
            },
            phase: source.phase.map(|phase| match phase {
                trail_api::SimulatorProfilePhase::Boot => TrailSimulatorProfilePhase::Boot,
                trail_api::SimulatorProfilePhase::Live => TrailSimulatorProfilePhase::Live,
            }),
            desired_disabled: source.desired_disabled,
            effective_disabled: source.effective_disabled,
            lost: source.lost,
            running_but_disabled: source.running_but_disabled,
            missing_in_runtime: source.missing_in_runtime,
            live_enabled_features: source
                .live_enabled_features
                .into_iter()
                .map(|enablement| {
                    Ok(TrailSimulatorFeatureEnablement {
                        decided_at: wire_timestamp(&enablement.decided_at, "decidedAt")?,
                        feature: enablement.feature,
                        reason: enablement.reason,
                    })
                })
                .collect::<Result<_, TrailClientError>>()?,
            catalog_version: source.catalog_version,
            runtime_build: source.runtime_build,
        })
    }
}

impl TryFrom<trail_api::SimulatorFeatureNotice> for TrailSimulatorFeatureNotice {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SimulatorFeatureNotice) -> Result<Self, TrailClientError> {
        Ok(Self {
            raised_at: wire_timestamp(&source.raised_at, "raisedAt")?,
            origin: match source.origin {
                trail_api::SimulatorFeatureNoticeOrigin::Action => {
                    TrailSimulatorFeatureNoticeOrigin::Action
                }
                trail_api::SimulatorFeatureNoticeOrigin::Application => {
                    TrailSimulatorFeatureNoticeOrigin::Application
                }
            },
            feature: source.feature,
            bundle_id: source.bundle_id,
            evidence: source.evidence,
        })
    }
}

impl From<trail_api::SimulatorHomeLayout> for TrailSimulatorHomeLayout {
    fn from(source: trail_api::SimulatorHomeLayout) -> Self {
        Self {
            apple_widgets: source.apple_widgets,
            pending: source.pending.map(|pending| match pending {
                trail_api::SimulatorHomeLayoutPending::ClearAppleWidgets => {
                    TrailSimulatorHomeLayoutChange::ClearAppleWidgets
                }
                trail_api::SimulatorHomeLayoutPending::Restore => {
                    TrailSimulatorHomeLayoutChange::Restore
                }
            }),
            can_restore: source.can_restore,
            apple_widgets_footprint_bytes: source.apple_widgets_footprint_bytes.map(bytes),
        }
    }
}

impl TryFrom<trail_api::SimulatorProfileResponse> for TrailSimulatorProfile {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SimulatorProfileResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            slim_enabled: source.slim_enabled,
            device_id: source.device_id,
            settings: source.settings.map(Into::into),
            state: source
                .state
                .map(TrailSimulatorProfileState::try_from)
                .transpose()?,
            notices: source
                .notices
                .into_iter()
                .map(TrailSimulatorFeatureNotice::try_from)
                .collect::<Result<_, _>>()?,
            home_layout: source.home_layout.map(Into::into),
            application: source
                .application
                .map(|application| TrailSimulatorApplicationFeatures {
                    bundle_id: application.bundle_id,
                    features: application
                        .features
                        .into_iter()
                        .map(|feature| TrailSimulatorApplicationFeatureEvidence {
                            feature: feature.feature,
                            evidence: feature.evidence,
                        })
                        .collect(),
                }),
        })
    }
}

impl From<trail_api::SimulatorProfileMeasurementResponse> for TrailSimulatorMeasurement {
    fn from(source: trail_api::SimulatorProfileMeasurementResponse) -> Self {
        Self {
            device_id: source.device_id,
            booted: source.booted,
            process_count: source.process_count,
            physical_footprint_bytes: source.physical_footprint_bytes.map(bytes),
            heaviest: source
                .heaviest
                .into_iter()
                .map(|process| TrailSimulatorProcess {
                    pid: process.pid,
                    name: process.name,
                    physical_footprint_bytes: bytes(process.physical_footprint_bytes),
                })
                .collect(),
            host_load_average_1m: source.host_load_average1m,
            host_swap_used_bytes: bytes(source.host_swap_used_bytes),
        }
    }
}
