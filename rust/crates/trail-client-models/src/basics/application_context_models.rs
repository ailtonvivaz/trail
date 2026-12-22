//! Which application is on screen, and whether the selected one is.

use serde::{Deserialize, Serialize};

use super::{ResponseMetadata, TrailClientErrorCode};

crate::wire_enum! {
    ApplicationContextSurface {
        Application => "application",
        Home => "home",
        SystemUi => "system-ui",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    ApplicationPresence {
        // On screen with focus.
        Foreground => "foreground",
        // On screen without focus, beside the focused application on a split screen.
        Visible => "visible",
        Obscured => "obscured",
        Background => "background",
        NotRunning => "not-running",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    ApplicationPresenceOrigin {
        Observed => "observed",
        Inferred => "inferred",
        Preserved => "preserved",
        Unresolved => "unresolved",
    }
}

crate::wire_enum! {
    ApplicationContextHealth {
        Starting => "starting",
        Healthy => "healthy",
        Recovering => "recovering",
        PullOnly => "pull-only",
        Stopped => "stopped",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationContextRevision {
    pub generation: u64,
    pub sequence: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationPresenceHint {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "instanceId", skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    pub revision: ApplicationContextRevision,
    #[serde(rename = "observedAtMonotonicNanoseconds")]
    pub observed_at_monotonic_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationPresenceSnapshot {
    #[serde(
        rename = "targetApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub target_application_id: Option<String>,
    #[serde(
        rename = "targetApplicationInstanceId",
        skip_serializing_if = "Option::is_none"
    )]
    pub target_application_instance_id: Option<String>,
    pub presence: ApplicationPresence,
    #[serde(rename = "observedSurface")]
    pub observed_surface: ApplicationContextSurface,
    #[serde(
        rename = "observedApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub observed_application_id: Option<String>,
    pub origin: ApplicationPresenceOrigin,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hint: Option<ApplicationPresenceHint>,
    pub revision: ApplicationContextRevision,
    #[serde(rename = "observedAtMonotonicNanoseconds")]
    pub observed_at_monotonic_nanoseconds: u64,
    pub relaunched: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplicationContextMetrics {
    pub event_count: u64,
    pub pull_count: u64,
    pub recovery_count: u64,
    pub ignored_observation_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationContextSnapshot {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    #[serde(rename = "sessionGeneration")]
    pub session_generation: u64,
    pub surface: ApplicationContextSurface,
    #[serde(
        rename = "surfaceApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub surface_application_id: Option<String>,
    /// Every application on screen, the focused one first; absent when unknown.
    #[serde(
        rename = "visibleApplicationIds",
        skip_serializing_if = "Option::is_none"
    )]
    pub visible_application_ids: Option<Vec<String>>,
    #[serde(
        rename = "selectedApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub selected_application_id: Option<String>,
    #[serde(
        rename = "applicationPresence",
        skip_serializing_if = "Option::is_none"
    )]
    pub application_presence: Option<ApplicationPresenceSnapshot>,
    #[serde(
        rename = "observationGeneration",
        skip_serializing_if = "Option::is_none"
    )]
    pub observation_generation: Option<u64>,
    #[serde(
        rename = "observationSequence",
        skip_serializing_if = "Option::is_none"
    )]
    pub observation_sequence: Option<u64>,
    #[serde(
        rename = "observedAtMonotonicNanoseconds",
        skip_serializing_if = "Option::is_none"
    )]
    pub observed_at_monotonic_nanoseconds: Option<u64>,
    pub health: ApplicationContextHealth,
    #[serde(rename = "lastFailureCode", skip_serializing_if = "Option::is_none")]
    pub last_failure_code: Option<TrailClientErrorCode>,
    pub metrics: ApplicationContextMetrics,
    pub metadata: ResponseMetadata,
}
