//! Which tools a device offers right now.

use serde::{Deserialize, Serialize};

use super::{ResponseMetadata, SafeDiagnostic};

crate::wire_enum! {
    ToolCapabilityId {
        Logs => "logs",
        Performance => "performance",
        Accessibility => "accessibility",
        Location => "location",
        Permissions => "permissions",
        Biometrics => "biometrics",
        Clipboard => "clipboard",
        AppData => "appData",
        Network => "network",
        Camera => "camera",
        ScreenReader => "screenReader",
        Regional => "regional",
        Microphone => "microphone",
    }
}

crate::wire_enum! {
    ToolCapabilityStatus {
        Ready => "ready",
        Degraded => "degraded",
        Unavailable => "unavailable",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ToolOperationAvailability {
    #[serde(rename = "operationId")]
    pub operation_id: String,
    pub status: ToolCapabilityStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ToolCapabilityAvailability {
    #[serde(rename = "capabilityId")]
    pub capability_id: ToolCapabilityId,
    pub status: ToolCapabilityStatus,
    pub operations: Vec<ToolOperationAvailability>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ToolCapabilityReport {
    #[serde(rename = "providerId")]
    pub provider_id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub capabilities: Vec<ToolCapabilityAvailability>,
    pub metadata: ResponseMetadata,
}
