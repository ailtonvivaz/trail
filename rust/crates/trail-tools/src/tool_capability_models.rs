//! Stable product vocabulary for optional device and application tooling.

use serde::{Deserialize, Serialize};
use trail_base::DeviceId;
use trail_device::SafeDiagnostic;

/// The independently discoverable capability domains. These identifiers are not package, target
/// or plugin identifiers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ToolCapabilityId {
    Logs,
    Performance,
    Accessibility,
    Location,
    Permissions,
    Biometrics,
    Clipboard,
    AppData,
    Network,
    Camera,
    ScreenReader,
    Regional,
}

impl ToolCapabilityId {
    pub const ALL: [Self; 12] = [
        Self::Logs,
        Self::Performance,
        Self::Accessibility,
        Self::Location,
        Self::Permissions,
        Self::Biometrics,
        Self::Clipboard,
        Self::AppData,
        Self::Network,
        Self::Camera,
        Self::ScreenReader,
        Self::Regional,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Logs => "logs",
            Self::Performance => "performance",
            Self::Accessibility => "accessibility",
            Self::Location => "location",
            Self::Permissions => "permissions",
            Self::Biometrics => "biometrics",
            Self::Clipboard => "clipboard",
            Self::AppData => "appData",
            Self::Network => "network",
            Self::Camera => "camera",
            Self::ScreenReader => "screenReader",
            Self::Regional => "regional",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Ordered by the wire spelling.
impl Ord for ToolCapabilityId {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_str().cmp(other.as_str())
    }
}

impl PartialOrd for ToolCapabilityId {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ToolCapabilityStatus {
    Ready,
    Degraded,
    Unavailable,
}

impl ToolCapabilityStatus {
    pub const ALL: [Self; 3] = [Self::Ready, Self::Degraded, Self::Unavailable];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::Degraded => "degraded",
            Self::Unavailable => "unavailable",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Availability reported for one operation in a capability domain.
///
/// Operation identifiers stay local to their capability slice. They are deliberately strings so
/// that adding a vertical slice does not require changing this catalog's public enum.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ToolOperationAvailability {
    pub id: String,
    pub status: ToolCapabilityStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

impl ToolOperationAvailability {
    pub fn new(
        id: impl Into<String>,
        status: ToolCapabilityStatus,
        diagnostic: Option<SafeDiagnostic>,
    ) -> Self {
        Self {
            id: id.into(),
            status,
            diagnostic,
        }
    }
}

/// Availability reported by a native provider for one capability domain.
///
/// Each vertical slice owns its operation vocabulary while the catalog remains able to describe
/// all slices without a generic executor. The constructor sorts operations for deterministic wire
/// output but deliberately does not remove duplicates: duplicate IDs are provider contract errors
/// and are rejected by the toolbox before a report can cross a wire boundary.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "AvailabilitySource")]
#[non_exhaustive]
pub struct ToolCapabilityAvailability {
    pub id: ToolCapabilityId,
    pub status: ToolCapabilityStatus,
    pub operations: Vec<ToolOperationAvailability>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

#[derive(Deserialize)]
struct AvailabilitySource {
    id: ToolCapabilityId,
    status: ToolCapabilityStatus,
    operations: Vec<ToolOperationAvailability>,
    diagnostic: Option<SafeDiagnostic>,
}

impl From<AvailabilitySource> for ToolCapabilityAvailability {
    fn from(source: AvailabilitySource) -> Self {
        Self::new(source.id, source.status, source.operations, source.diagnostic)
    }
}

impl ToolCapabilityAvailability {
    pub fn new(
        id: ToolCapabilityId,
        status: ToolCapabilityStatus,
        mut operations: Vec<ToolOperationAvailability>,
        diagnostic: Option<SafeDiagnostic>,
    ) -> Self {
        operations.sort_by(|lhs, rhs| {
            lhs.id
                .cmp(&rhs.id)
                .then_with(|| lhs.status.as_str().cmp(rhs.status.as_str()))
                .then_with(|| {
                    diagnostic_sort_key(lhs.diagnostic.as_ref())
                        .cmp(&diagnostic_sort_key(rhs.diagnostic.as_ref()))
                })
        });
        Self {
            id,
            status,
            operations,
            diagnostic,
        }
    }
}

fn diagnostic_sort_key(diagnostic: Option<&SafeDiagnostic>) -> String {
    let Some(diagnostic) = diagnostic else {
        return String::new();
    };
    let mut fields: Vec<(&str, &str)> = diagnostic
        .fields
        .iter()
        .map(|field| (field.key.as_str(), field.value.as_str()))
        .collect();
    fields.sort_unstable();
    let fields = fields
        .iter()
        .map(|(key, value)| format!("{key}={value}"))
        .collect::<Vec<_>>()
        .join("&");
    format!(
        "{}\u{1F}{}\u{1F}{fields}",
        diagnostic.code, diagnostic.message
    )
}

/// Deterministic capability snapshot bound to exactly one live Session generation.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "ReportSource")]
#[non_exhaustive]
pub struct ToolCapabilityReport {
    #[serde(rename = "providerID")]
    pub provider_id: String,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub capabilities: Vec<ToolCapabilityAvailability>,
}

#[derive(Deserialize)]
struct ReportSource {
    #[serde(rename = "providerID")]
    provider_id: String,
    #[serde(rename = "deviceID")]
    device_id: DeviceId,
    #[serde(rename = "sessionID")]
    session_id: String,
    generation: u64,
    capabilities: Vec<ToolCapabilityAvailability>,
}

impl From<ReportSource> for ToolCapabilityReport {
    fn from(source: ReportSource) -> Self {
        Self::new(
            source.provider_id,
            source.device_id,
            source.session_id,
            source.generation,
            source.capabilities,
        )
    }
}

impl ToolCapabilityReport {
    pub fn new(
        provider_id: impl Into<String>,
        device_id: DeviceId,
        session_id: impl Into<String>,
        generation: u64,
        mut capabilities: Vec<ToolCapabilityAvailability>,
    ) -> Self {
        capabilities.sort_by_key(|capability| capability.id);
        Self {
            provider_id: provider_id.into(),
            device_id,
            session_id: session_id.into(),
            generation,
            capabilities,
        }
    }
}
