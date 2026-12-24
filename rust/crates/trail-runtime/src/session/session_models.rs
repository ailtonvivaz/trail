//! What a Session is from the outside: its generation, owners, claims and reports.

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

pub use trail_api::ClientKind as SessionClientKind;

use crate::text::{is_control_scalar, trimmed};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct GenerationToken {
    #[serde(rename = "daemonBootID")]
    pub daemon_boot_id: String,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "bootIdentity")]
    pub boot_identity: String,
    pub ordinal: u64,
    #[serde(rename = "sessionID")]
    pub session_id: String,
}

/// What a finite operation does to the device, which says whether it may run twice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionOperationKind {
    /// Only reads the device (the screen, its apps, a setting) or waits on it: running it again
    /// changes nothing.
    Read,
    /// May change the device: never repeated by the runtime.
    Change,
}

pub trait SessionClientKindExt {
    /// Whether an owner of this kind is a client someone runs (CLI, MCP, another Desktop), as
    /// opposed to the daemon's own work or a test.
    fn is_presence(&self) -> bool;
    /// Whether an owner of this kind only reads a physical device the person asked to use: the
    /// daemon's own work, and the apps, where using a device is an explicit gesture. It may read
    /// through a Session someone else opened, but never opens one and never keeps one from
    /// retiring. A CLI or MCP command names its device, so it opens it.
    fn opens_only_used_devices(&self) -> bool;
    /// Whether an owner of this kind participates in single-agent exclusive device control.
    /// Desktop and Remote represent the same human and never reserve exclusive agent control.
    fn is_agent_control_client(&self) -> bool;
}

impl SessionClientKindExt for SessionClientKind {
    fn is_presence(&self) -> bool {
        match self {
            Self::Cli | Self::Desktop | Self::Mcp | Self::Remote => true,
            Self::Test | Self::Unknown | Self::Daemon => false,
        }
    }

    fn opens_only_used_devices(&self) -> bool {
        match self {
            Self::Desktop | Self::Remote | Self::Daemon => true,
            Self::Cli | Self::Mcp | Self::Test | Self::Unknown => false,
        }
    }

    fn is_agent_control_client(&self) -> bool {
        match self {
            Self::Cli | Self::Mcp => true,
            Self::Desktop | Self::Remote | Self::Test | Self::Unknown | Self::Daemon => false,
        }
    }
}

/// A client's display name as the daemon keeps it: data, never localized ("Claude Code").
pub struct SessionClientName;

impl SessionClientName {
    /// At most this many UTF-8 bytes are kept.
    pub const MAXIMUM_BYTES: usize = 64;

    /// Drops control characters, trims and cuts to `MAXIMUM_BYTES` on a character boundary; `None`
    /// when nothing is left.
    pub fn sanitized(raw: Option<&str>) -> Option<String> {
        use unicode_segmentation::UnicodeSegmentation;
        let cleaned: String = raw?.chars().filter(|&c| !is_control_scalar(c)).collect();
        let mut result = String::new();
        for character in trimmed(&cleaned).graphemes(true) {
            if result.len() + character.len() > Self::MAXIMUM_BYTES {
                break;
            }
            result.push_str(character);
        }
        (!result.is_empty()).then_some(result)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SessionOwnerRequest {
    #[serde(rename = "clientKind")]
    pub client_kind: SessionClientKind,
    #[serde(rename = "clientInstanceID")]
    pub client_instance_id: String,
    pub operation: String,
    #[serde(rename = "correlationID")]
    pub correlation_id: String,
    /// The client's display name (`X-Trail-Client-Name`), sanitized; `None` when it sent none.
    #[serde(rename = "clientName", default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
}

impl SessionOwnerRequest {
    pub fn new(
        client_kind: SessionClientKind,
        client_instance_id: impl Into<String>,
        operation: impl Into<String>,
        correlation_id: impl Into<String>,
        client_name: Option<&str>,
    ) -> TrailResult<Self> {
        let client_instance_id = client_instance_id.into();
        let operation = operation.into();
        let correlation_id = correlation_id.into();
        if client_instance_id.is_empty() || operation.is_empty() || correlation_id.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Session owner fields must not be empty."));
        }
        Ok(Self {
            client_kind,
            client_instance_id,
            operation,
            correlation_id,
            client_name: SessionClientName::sanitized(client_name),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionOwnerSnapshot {
    #[serde(rename = "ownerID")]
    pub owner_id: String,
    #[serde(rename = "clientKind")]
    pub client_kind: SessionClientKind,
    #[serde(rename = "clientInstanceID")]
    pub client_instance_id: String,
    pub operation: String,
    #[serde(rename = "correlationID")]
    pub correlation_id: String,
    #[serde(rename = "acquiredMonotonicNanoseconds")]
    pub acquired_monotonic_nanoseconds: u64,
    #[serde(rename = "clientName", default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    /// The lease this owner holds, matching its `SessionLeaseChange`s; never encoded.
    #[serde(skip)]
    pub lease_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionClaimKind {
    RunnerMaintenance,
    InteractiveInput,
    /// A Scenario Run: while it is held, only its own lease changes the device; every other lease
    /// still reads it.
    ScenarioRun,
}

impl SessionClaimKind {
    pub const ALL: [Self; 3] = [Self::RunnerMaintenance, Self::InteractiveInput, Self::ScenarioRun];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::RunnerMaintenance => "runnerMaintenance",
            Self::InteractiveInput => "interactiveInput",
            Self::ScenarioRun => "scenarioRun",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionClaimSnapshot {
    #[serde(rename = "claimID")]
    pub claim_id: String,
    pub kind: SessionClaimKind,
    #[serde(rename = "ownerID")]
    pub owner_id: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionLifecycleState {
    Creating,
    Ready,
    Retiring,
    Quarantined,
}

impl SessionLifecycleState {
    pub const ALL: [Self; 4] = [Self::Creating, Self::Ready, Self::Retiring, Self::Quarantined];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Creating => "creating",
            Self::Ready => "ready",
            Self::Retiring => "retiring",
            Self::Quarantined => "quarantined",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionHealth {
    Healthy,
    Degraded,
    Failed,
    Unknown,
}

impl SessionHealth {
    pub const ALL: [Self; 4] = [Self::Healthy, Self::Degraded, Self::Failed, Self::Unknown];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Healthy => "healthy",
            Self::Degraded => "degraded",
            Self::Failed => "failed",
            Self::Unknown => "unknown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionReadiness {
    NotProbed,
    Probing,
    Ready,
    Failed,
}

impl SessionReadiness {
    pub const ALL: [Self; 4] = [Self::NotProbed, Self::Probing, Self::Ready, Self::Failed];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::NotProbed => "notProbed",
            Self::Probing => "probing",
            Self::Ready => "ready",
            Self::Failed => "failed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionSnapshot {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    #[serde(rename = "daemonBootID")]
    pub daemon_boot_id: String,
    pub generation: u64,
    #[serde(rename = "bootIdentity", default, skip_serializing_if = "Option::is_none")]
    pub boot_identity: Option<String>,
    pub state: SessionLifecycleState,
    pub readiness: SessionReadiness,
    pub owners: Vec<SessionOwnerSnapshot>,
    pub claims: Vec<SessionClaimSnapshot>,
    pub refcount: usize,
    pub health: SessionHealth,
    #[serde(rename = "createdMonotonicNanoseconds")]
    pub created_monotonic_nanoseconds: u64,
    #[serde(rename = "idleSinceMonotonicNanoseconds", default, skip_serializing_if = "Option::is_none")]
    pub idle_since_monotonic_nanoseconds: Option<u64>,
    #[serde(rename = "lastFailure", default, skip_serializing_if = "Option::is_none")]
    pub last_failure: Option<TrailErrorCode>,
    #[serde(rename = "staleReleaseCount")]
    pub stale_release_count: u64,
    /// Passive companions of the device's generations (`sessionGenerations`), not leases: they do
    /// not count in `refcount` and do not keep the Session alive.
    #[serde(rename = "passiveCompanions")]
    pub passive_companions: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionPingReceipt {
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "roundTripNanoseconds")]
    pub round_trip_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionMutationReceipt {
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub label: String,
    pub committed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CleanupFailure {
    pub resource: String,
    pub code: TrailErrorCode,
    pub message: String,
}

impl CleanupFailure {
    pub fn new(resource: impl Into<String>, code: TrailErrorCode, message: impl Into<String>) -> Self {
        Self { resource: resource.into(), code, message: message.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SessionTeardownReport {
    #[serde(rename = "resourceAbsenceProven")]
    pub resource_absence_proven: bool,
    pub failures: Vec<CleanupFailure>,
}

impl SessionTeardownReport {
    pub fn new(resource_absence_proven: bool, failures: Vec<CleanupFailure>) -> Self {
        Self { resource_absence_proven, failures }
    }

    /// Absence proven with nothing left over.
    pub fn clean() -> Self {
        Self::new(true, Vec::new())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionPingScope {
    /// Full functional round-trip, including a Runner the adapter starts on demand.
    Functional,
    /// The lease fence only: host substrate plus an already-live Runner. Never starts a Runner.
    Lease,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SessionSetupFailure {
    pub error: TrailError,
    pub resource_absence_proven: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeShutdownReport {
    pub cleanup_failures: Vec<CleanupFailure>,
}

/// People share the device view. Each agent has a separate app of interest.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ApplicationSelectionKey {
    Shared,
    Agent(SessionClientKind, Arc<str>),
}

impl ApplicationSelectionKey {
    pub fn new(kind: SessionClientKind, instance_id: &str) -> Self {
        if kind.is_agent_control_client() { Self::Agent(kind, instance_id.into()) } else { Self::Shared }
    }

    pub fn of(owner: &SessionOwnerSnapshot) -> Self {
        Self::new(owner.client_kind, &owner.client_instance_id)
    }
}
