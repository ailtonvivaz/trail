//! An application's icon.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

crate::wire_enum! {
    ApplicationIconUnavailableReason {
        ApplicationNotInstalled => "application_not_installed",
        IconNotDeclared => "icon_not_declared",
        IconAssetMissing => "icon_asset_missing",
        IconAssetUnreadable => "icon_asset_unreadable",
        InvalidImage => "invalid_image",
        UnsupportedMediaType => "unsupported_media_type",
        PayloadTooLarge => "payload_too_large",
        ProviderUnavailable => "provider_unavailable",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ApplicationIconAvailability {
    #[serde(rename = "available")]
    Available {},
    #[serde(rename = "unavailable")]
    Unavailable {
        #[serde(rename = "_0")]
        reason: ApplicationIconUnavailableReason,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationIconDescriptor {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub availability: ApplicationIconAvailability,
    #[serde(rename = "mediaType", skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    #[serde(rename = "byteCount")]
    pub byte_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ApplicationIconResult {
    pub descriptor: ApplicationIconDescriptor,
    pub data: Option<Vec<u8>>,
    pub metadata: ResponseMetadata,
}

/// A flat, JSON-friendly view of an icon descriptor for CLI and MCP output.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationIconSummary {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub available: bool,
    #[serde(rename = "unavailableReason", skip_serializing_if = "Option::is_none")]
    pub unavailable_reason: Option<ApplicationIconUnavailableReason>,
    #[serde(rename = "mediaType", skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    #[serde(rename = "byteCount")]
    pub byte_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
}

impl From<&ApplicationIconDescriptor> for ApplicationIconSummary {
    fn from(descriptor: &ApplicationIconDescriptor) -> Self {
        let (available, unavailable_reason) = match descriptor.availability {
            ApplicationIconAvailability::Available {} => (true, None),
            ApplicationIconAvailability::Unavailable { reason } => (false, Some(reason)),
        };
        Self {
            application_id: descriptor.application_id.clone(),
            available,
            unavailable_reason,
            media_type: descriptor.media_type.clone(),
            byte_count: descriptor.byte_count,
            sha256: descriptor.sha256.clone(),
            revision: descriptor.revision.clone(),
        }
    }
}
