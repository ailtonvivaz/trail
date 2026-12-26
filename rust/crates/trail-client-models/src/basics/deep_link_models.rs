//! Deep links saved for an application.

use serde::{Deserialize, Serialize};

use super::{ResponseMetadata, Timestamp};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SavedDeepLink {
    pub id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub name: String,
    pub url: String,
    #[serde(rename = "createdAt")]
    pub created_at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SavedDeepLinkCollection {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub links: Vec<SavedDeepLink>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SavedDeepLinkDeletion {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "linkId")]
    pub link_id: String,
    pub deleted: bool,
    pub metadata: ResponseMetadata,
}
