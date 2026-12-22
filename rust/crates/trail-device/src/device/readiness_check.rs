//! The Doctor's read-only checks.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::SafeDiagnostic;

string_enum! {
    pub enum ReadinessCheckStatus {
        Passed = "passed",
        /// Does not stop use, but something works worse (or not at all) until the user acts.
        Attention = "attention",
        /// Stops use until the user acts.
        Blocked = "blocked",
        /// The check could not be read; the cause is in the debug log.
        Unknown = "unknown",
    }
}

/// One read-only check of the Doctor.
///
/// `diagnostic` is required unless the check passed: a passed check may still carry one for its
/// fields (for example the adb server version), but never needs it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "ReadinessCheckFields")]
#[non_exhaustive]
pub struct ReadinessCheck {
    /// Stable identifier of what was checked, e.g. `adb_server`.
    pub code: String,
    pub status: ReadinessCheckStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

#[derive(Deserialize)]
struct ReadinessCheckFields {
    code: String,
    status: ReadinessCheckStatus,
    diagnostic: Option<SafeDiagnostic>,
}

impl TryFrom<ReadinessCheckFields> for ReadinessCheck {
    type Error = String;

    fn try_from(fields: ReadinessCheckFields) -> Result<Self, String> {
        Self::new(fields.code, fields.status, fields.diagnostic).map_err(|error| error.message)
    }
}

impl ReadinessCheck {
    pub fn new(
        code: impl Into<String>,
        status: ReadinessCheckStatus,
        diagnostic: Option<SafeDiagnostic>,
    ) -> TrailResult<Self> {
        let code = code.into();
        if code.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A readiness check code must not be empty.",
            ));
        }
        if status != ReadinessCheckStatus::Passed && diagnostic.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A readiness check that did not pass requires a diagnostic.",
            )
            .detail("check", code));
        }
        Ok(Self {
            code,
            status,
            diagnostic,
        })
    }

    /// A check that passed, optionally carrying what it read as diagnostic fields.
    pub fn passed(
        code: impl Into<String>,
        diagnostic: Option<SafeDiagnostic>,
    ) -> TrailResult<Self> {
        Self::new(code, ReadinessCheckStatus::Passed, diagnostic)
    }

    /// Whether the user has something to act on.
    pub fn needs_attention(&self) -> bool {
        self.status != ReadinessCheckStatus::Passed
    }
}

/// The Doctor's view of one physical device the adapter lists.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PhysicalDeviceReadiness {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub name: String,
    pub checks: Vec<ReadinessCheck>,
}

impl PhysicalDeviceReadiness {
    pub fn new(device_id: DeviceId, name: impl Into<String>, checks: Vec<ReadinessCheck>) -> Self {
        Self {
            device_id,
            name: name.into(),
            checks,
        }
    }
}
