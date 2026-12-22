//! The Simulator profile in the wire's vocabulary and back.
//!
//! The labels travel raw. A surface shows features, but a report, a Capture stamp or a bug filed
//! against Trail needs the exact labels the guest was told about.

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    SimulatorAppFeatureEvidence, SimulatorFeatureId, SimulatorFeatureNotice,
    SimulatorFeatureNoticeOrigin, SimulatorHomeLayoutChange, SimulatorHomeLayoutStatus,
    SimulatorProfileCatalogSummary, SimulatorProfileCondition, SimulatorProfileConfig,
    SimulatorProfileMeasurement, SimulatorProfilePhase, SimulatorProfileSettings,
    SimulatorProfileState,
};

use crate::core::mapping::{clamped, same_variants, wire_date};
use crate::core::metadata::metadata;

/// What a surface gets back when it asks about, or changes, a Simulator profile.
#[derive(Debug, Clone)]
pub struct DaemonSimulatorProfileReport {
    pub config: SimulatorProfileConfig,
    pub device_id: Option<DeviceId>,
    pub settings: Option<SimulatorProfileSettings>,
    pub state: Option<SimulatorProfileState>,
    pub notices: Vec<SimulatorFeatureNotice>,
    /// The home screen layout, when the platform can read one for this device.
    pub home_layout: Option<SimulatorHomeLayoutStatus>,
    /// What one installed app (by bundle id) declares about the features it uses, when a surface
    /// asked.
    pub application: Option<(String, Vec<SimulatorAppFeatureEvidence>)>,
}

pub fn simulator_profile_catalog(
    summary: &SimulatorProfileCatalogSummary,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SimulatorProfileCatalogResponse {
    api::SimulatorProfileCatalogResponse {
        version: summary.version,
        validated_runtime_builds: summary.validated_runtime_builds.clone(),
        features: summary
            .features
            .iter()
            .map(|feature| api::SimulatorFeatureSummary {
                id: feature.id.raw_value.clone(),
                group: feature.group.clone(),
                requires: feature
                    .requires
                    .iter()
                    .map(|id| id.raw_value.clone())
                    .collect(),
                labels: feature.labels.clone(),
                hidden: feature.hidden,
                absence_proves: feature.absence_proves,
                device: feature.is_device_feature,
            })
            .collect(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn simulator_profile(
    report: &DaemonSimulatorProfileReport,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SimulatorProfileResponse {
    api::SimulatorProfileResponse {
        slim_enabled: report.config.is_slim_enabled,
        device_id: report.device_id.as_ref().map(|id| id.as_str().to_owned()),
        settings: report.settings.as_ref().map(simulator_profile_settings),
        state: report.state.as_ref().map(simulator_profile_state),
        notices: report.notices.iter().map(simulator_feature_notice).collect(),
        home_layout: report.home_layout.as_ref().map(simulator_home_layout),
        application: report
            .application
            .as_ref()
            .map(|(bundle_id, evidence)| api::SimulatorApplicationFeatures {
                bundle_id: bundle_id.clone(),
                features: evidence
                    .iter()
                    .map(|item| api::SimulatorApplicationFeatureEvidence {
                        feature: item.feature.raw_value.clone(),
                        evidence: item.evidence.clone(),
                    })
                    .collect(),
            }),
        metadata: metadata(correlation_id, version),
    }
}

same_variants!(fn home_layout_change(SimulatorHomeLayoutChange) -> api::SimulatorHomeLayoutPending {
    ClearAppleWidgets, Restore,
});

pub fn simulator_home_layout(status: &SimulatorHomeLayoutStatus) -> api::SimulatorHomeLayout {
    api::SimulatorHomeLayout {
        apple_widgets: status.apple_widgets,
        pending: status.pending.map(home_layout_change),
        can_restore: status.can_restore,
        apple_widgets_footprint_bytes: status.apple_widgets_footprint_bytes.map(clamped),
    }
}

pub fn simulator_profile_measurement(
    measurement: &SimulatorProfileMeasurement,
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::SimulatorProfileMeasurementResponse {
    api::SimulatorProfileMeasurementResponse {
        device_id: device_id.as_str().to_owned(),
        booted: measurement.is_booted(),
        process_count: measurement.process_count,
        physical_footprint_bytes: measurement.physical_footprint_bytes.map(clamped),
        heaviest: measurement
            .heaviest
            .iter()
            .map(|process| api::SimulatorProfileProcess {
                pid: i64::from(process.pid),
                name: process.name.clone(),
                physical_footprint_bytes: clamped(process.physical_footprint_bytes),
            })
            .collect(),
        host_load_average1m: measurement.host_load_average_1m,
        host_swap_used_bytes: clamped(measurement.host_swap_used_bytes),
        metadata: metadata(correlation_id, version),
    }
}

fn sorted<'a>(values: impl Iterator<Item = &'a String>) -> Vec<String> {
    let mut values: Vec<String> = values.cloned().collect();
    values.sort();
    values
}

pub fn simulator_profile_settings(
    source: &SimulatorProfileSettings,
) -> api::SimulatorProfileSettings {
    api::SimulatorProfileSettings {
        slim_enabled: source.is_slim_enabled,
        enabled_features: sorted(source.enabled_features.iter().map(|id| &id.raw_value)),
        disabled_features: sorted(source.disabled_features.iter().map(|id| &id.raw_value)),
        keep_labels: sorted(source.keep_labels.iter()),
    }
}

same_variants!(fn condition(SimulatorProfileCondition) -> api::SimulatorProfileCondition {
    Stock, Slim, Undoing, Ineffective, UnsupportedRuntime, ForeignOverrides,
});

same_variants!(fn phase(SimulatorProfilePhase) -> api::SimulatorProfilePhase { Boot, Live });

pub fn simulator_profile_state(source: &SimulatorProfileState) -> api::SimulatorProfileState {
    api::SimulatorProfileState {
        condition: condition(source.condition),
        phase: source.phase.map(phase),
        desired_disabled: source.desired_disabled.clone(),
        effective_disabled: source.effective_disabled.clone(),
        lost: source.lost.clone(),
        running_but_disabled: source.running_but_disabled.clone(),
        missing_in_runtime: source.missing_in_runtime.clone(),
        live_enabled_features: source
            .live_enabled_features
            .iter()
            .map(|enablement| api::SimulatorFeatureEnablement {
                feature: enablement.feature.raw_value.clone(),
                reason: enablement.reason.clone(),
                decided_at: wire_date(enablement.decided_at),
            })
            .collect(),
        catalog_version: source.catalog_version,
        runtime_build: source.runtime_build.clone(),
    }
}

pub fn simulator_feature_notice(source: &SimulatorFeatureNotice) -> api::SimulatorFeatureNotice {
    let (origin, bundle_id, evidence) = match &source.origin {
        SimulatorFeatureNoticeOrigin::Action { name } => (
            api::SimulatorFeatureNoticeOrigin::Action,
            None,
            name.clone(),
        ),
        SimulatorFeatureNoticeOrigin::Application {
            bundle_id,
            evidence,
        } => (
            api::SimulatorFeatureNoticeOrigin::Application,
            Some(bundle_id.clone()),
            evidence.clone(),
        ),
    };
    api::SimulatorFeatureNotice {
        feature: source.feature.raw_value.clone(),
        origin,
        bundle_id,
        evidence,
        raised_at: wire_date(source.raised_at),
    }
}

fn change_text(operation: api::SimulatorProfileChangeOperation) -> String {
    match serde_json::to_value(operation) {
        Ok(serde_json::Value::String(text)) => text,
        // A unit variant of a string enum always encodes to a string.
        _ => String::new(),
    }
}

/// A change request names exactly one operation, and each operation has what it needs.
pub fn require_feature(
    raw: Option<&str>,
    operation: api::SimulatorProfileChangeOperation,
) -> TrailResult<SimulatorFeatureId> {
    match raw {
        Some(raw) if !raw.is_empty() => Ok(SimulatorFeatureId {
            raw_value: raw.to_owned(),
        }),
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "This Simulator profile change needs the feature to act on.",
        )
        .detail("operation", change_text(operation))),
    }
}

pub fn require_device_selector(
    raw: Option<&str>,
    operation: api::SimulatorProfileChangeOperation,
) -> TrailResult<String> {
    match raw {
        Some(raw) if !raw.is_empty() => Ok(raw.to_owned()),
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "This Simulator profile change needs the device it applies to.",
        )
        .detail("operation", change_text(operation))),
    }
}
