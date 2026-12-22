//! The use axis of a device: what the daemon was asked and what its Session does about it.

use serde::{Deserialize, Serialize};
use trail_base::TrailErrorCode;

/// Where a device stands on the use axis.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DeviceUsageState {
    /// Nobody asked Trail to keep using the device.
    Free,
    /// The user asked to use it and its Session is opening, for the first time.
    Opening,
    /// The user asked to use it and its Session is ready (virtual: a client holds a long lease).
    InUse,
    /// The user asked to use it, the Session ended or the device went away, and Trail is
    /// reconnecting on its own.
    Reconnecting,
    /// The user asked to use it and the Session cannot open for a reason that retrying alone does
    /// not fix (`failure_code`). The request stays until the user stops it or tries again.
    Failed,
}

impl DeviceUsageState {
    pub const ALL: [Self; 5] = [
        Self::Free,
        Self::Opening,
        Self::InUse,
        Self::Reconnecting,
        Self::Failed,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Free => "free",
            Self::Opening => "opening",
            Self::InUse => "inUse",
            Self::Reconnecting => "reconnecting",
            Self::Failed => "failed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// The use axis of one device.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceUsage {
    pub state: DeviceUsageState,
    /// Whether the daemon holds a use request for the device. Memory only: a daemon restart clears
    /// it.
    pub requested: bool,
    /// Finite operations (a screenshot, a tap, a wait) running on the device's Session now. They do
    /// not change `state`: a short command never makes the list flash "In Use".
    #[serde(rename = "activeOperations")]
    pub active_operations: usize,
    /// Why `state` is `Failed`.
    #[serde(rename = "failureCode", default, skip_serializing_if = "Option::is_none")]
    pub failure_code: Option<TrailErrorCode>,
    /// The failure's `reason` detail when it named one: a closed snake_case token a client words
    /// (what happened and what to do), never text.
    #[serde(rename = "failureReason", default, skip_serializing_if = "Option::is_none")]
    pub failure_reason: Option<String>,
}

impl DeviceUsage {
    pub fn new(state: DeviceUsageState, requested: bool) -> Self {
        Self {
            state,
            requested,
            active_operations: 0,
            failure_code: None,
            failure_reason: None,
        }
    }

    /// No request, no Session activity.
    pub fn free() -> Self {
        Self::new(DeviceUsageState::Free, false)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionUsagePhase {
    Vacant,
    Opening,
    Ready,
    Ending,
    Closed,
}

/// What a session slot knows that the use axis reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SessionUsageFacts {
    pub phase: SessionUsagePhase,
    /// Leases of the ready generation that carry one finite operation.
    pub finite_operations: usize,
    /// A client someone runs (CLI, MCP, Desktop) holds a lease on the ready generation that is not
    /// one finite operation: a long hold such as the mirror or an explicit Session.
    pub has_client_lease: bool,
}

impl SessionUsageFacts {
    pub const VACANT: Self = Self {
        phase: SessionUsagePhase::Vacant,
        finite_operations: 0,
        has_client_lease: false,
    };
}
