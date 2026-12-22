//! Application icons: bounded, typed, revisioned by content.

use std::collections::HashMap;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use sha2::{Digest, Sha256};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::text::trimmed;

pub struct ApplicationIconLimits;

impl ApplicationIconLimits {
    /// The public boundary never accepts an icon large enough to become an unbounded JSON or
    /// in-memory payload. Providers must enforce this before reading or transporting the asset.
    pub const MAXIMUM_PAYLOAD_BYTES: usize = 4 * 1_024 * 1_024;
    pub const MAXIMUM_SOURCE_REVISION_BYTES: usize = 512;
    pub const MAXIMUM_CACHE_ENTRIES: usize = 128;
    pub const MAXIMUM_CACHE_PAYLOAD_BYTES: usize = 32 * 1_024 * 1_024;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApplicationIconUnavailableReason {
    ApplicationNotInstalled,
    IconNotDeclared,
    IconAssetMissing,
    IconAssetUnreadable,
    InvalidImage,
    UnsupportedMediaType,
    PayloadTooLarge,
    ProviderUnavailable,
}

impl ApplicationIconUnavailableReason {
    pub const ALL: [Self; 8] = [
        Self::ApplicationNotInstalled,
        Self::IconNotDeclared,
        Self::IconAssetMissing,
        Self::IconAssetUnreadable,
        Self::InvalidImage,
        Self::UnsupportedMediaType,
        Self::PayloadTooLarge,
        Self::ProviderUnavailable,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ApplicationNotInstalled => "application_not_installed",
            Self::IconNotDeclared => "icon_not_declared",
            Self::IconAssetMissing => "icon_asset_missing",
            Self::IconAssetUnreadable => "icon_asset_unreadable",
            Self::InvalidImage => "invalid_image",
            Self::UnsupportedMediaType => "unsupported_media_type",
            Self::PayloadTooLarge => "payload_too_large",
            Self::ProviderUnavailable => "provider_unavailable",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ApplicationIconAvailability {
    Available,
    Unavailable(ApplicationIconUnavailableReason),
}

/// The encoded shape: `{"available":{}}` or `{"unavailable":{"_0":"<reason>"}}`.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum EncodedAvailability {
    Available {},
    Unavailable {
        #[serde(rename = "_0")]
        reason: ApplicationIconUnavailableReason,
    },
}

impl Serialize for ApplicationIconAvailability {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match *self {
            Self::Available => EncodedAvailability::Available {},
            Self::Unavailable(reason) => EncodedAvailability::Unavailable { reason },
        }
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for ApplicationIconAvailability {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(match EncodedAvailability::deserialize(deserializer)? {
            EncodedAvailability::Available {} => Self::Available,
            EncodedAvailability::Unavailable { reason } => Self::Unavailable(reason),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ApplicationIconDescriptor {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub availability: ApplicationIconAvailability,
    #[serde(rename = "mediaType", default, skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    #[serde(rename = "byteCount")]
    pub byte_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
}

/// Canonical, provider-neutral application icon. Bytes remain binary from provider to Client.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ApplicationIcon {
    pub descriptor: ApplicationIconDescriptor,
    #[serde(
        default,
        with = "base64_bytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub data: Option<Vec<u8>>,
}

mod base64_bytes {
    use super::*;

    pub fn serialize<S: Serializer>(
        data: &Option<Vec<u8>>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        match data {
            Some(data) => serializer.serialize_str(&STANDARD.encode(data)),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Vec<u8>>, D::Error> {
        Option::<String>::deserialize(deserializer)?
            .map(|text| STANDARD.decode(text).map_err(serde::de::Error::custom))
            .transpose()
    }
}

impl ApplicationIcon {
    pub fn new(
        application_id: impl Into<String>,
        media_type: &str,
        data: Vec<u8>,
    ) -> TrailResult<Self> {
        let application_id = application_id.into();
        Self::validate_application_id(&application_id)?;
        if data.is_empty() || data.len() > ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "An application icon payload must be non-empty and bounded.",
            )
            .detail(
                "maximumBytes",
                ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES.to_string(),
            ));
        }
        let normalized = trimmed(media_type).to_lowercase();
        if Self::detected_media_type(&data) != Some(normalized.as_str()) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The application icon media type does not match its bytes.",
            ));
        }
        let digest = Self::sha256(&data);
        Ok(Self {
            descriptor: ApplicationIconDescriptor {
                application_id,
                availability: ApplicationIconAvailability::Available,
                media_type: Some(normalized),
                byte_count: data.len(),
                sha256: Some(digest.clone()),
                // The content digest is the authoritative public revision. Reinstallation with
                // identical art keeps the revision stable; any byte change invalidates it.
                revision: Some(digest),
            },
            data: Some(data),
        })
    }

    pub fn unavailable(
        application_id: impl Into<String>,
        reason: ApplicationIconUnavailableReason,
    ) -> TrailResult<Self> {
        let application_id = application_id.into();
        Self::validate_application_id(&application_id)?;
        Ok(Self {
            descriptor: ApplicationIconDescriptor {
                application_id,
                availability: ApplicationIconAvailability::Unavailable(reason),
                media_type: None,
                byte_count: 0,
                sha256: None,
                revision: None,
            },
            data: None,
        })
    }

    pub fn detected_media_type(data: &[u8]) -> Option<&'static str> {
        if data.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return Some("image/png");
        }
        if data.starts_with(&[0xFF, 0xD8, 0xFF]) {
            return Some("image/jpeg");
        }
        if data.len() >= 12 && &data[..4] == b"RIFF" && &data[8..12] == b"WEBP" {
            return Some("image/webp");
        }
        None
    }

    fn validate_application_id(application_id: &str) -> TrailResult<()> {
        if trimmed(application_id).is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application identifier must not be empty.",
            )
            .detail("field", "applicationId"));
        }
        Ok(())
    }

    fn sha256(data: &[u8]) -> String {
        Sha256::digest(data)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }
}

/// Cache identity is deliberately distinct from the public content revision. Providers derive
/// `source_revision` from authoritative installed-artifact metadata before reading bytes; the
/// resulting icon then carries the SHA-256 content revision exposed across the public boundary.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ApplicationIconCacheKey {
    pub device_id: DeviceId,
    pub application_id: String,
    pub source_revision: String,
}

impl ApplicationIconCacheKey {
    pub fn new(
        device_id: DeviceId,
        application_id: impl Into<String>,
        source_revision: impl Into<String>,
    ) -> TrailResult<Self> {
        let application_id = application_id.into();
        let source_revision = source_revision.into();
        if trimmed(&application_id).is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application icon cache identity requires an application identifier.",
            ));
        }
        if source_revision.is_empty()
            || source_revision.len() > ApplicationIconLimits::MAXIMUM_SOURCE_REVISION_BYTES
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application icon source revision must be non-empty and bounded.",
            )
            .detail(
                "maximumBytes",
                ApplicationIconLimits::MAXIMUM_SOURCE_REVISION_BYTES.to_string(),
            ));
        }
        Ok(Self {
            device_id,
            application_id,
            source_revision,
        })
    }
}

type Identity = (DeviceId, String);

/// Small session-local FIFO cache. A new source revision actively fences the previous entry for
/// the same device/application, while aggregate byte and entry limits prevent icon inventories
/// from growing without bound.
#[derive(Debug)]
pub struct ApplicationIconCache {
    maximum_entries: usize,
    maximum_payload_bytes: usize,
    entries: HashMap<ApplicationIconCacheKey, ApplicationIcon>,
    latest_keys: HashMap<Identity, ApplicationIconCacheKey>,
    insertion_order: Vec<ApplicationIconCacheKey>,
    stored_payload_bytes: usize,
}

impl Default for ApplicationIconCache {
    fn default() -> Self {
        Self::new(
            ApplicationIconLimits::MAXIMUM_CACHE_ENTRIES,
            ApplicationIconLimits::MAXIMUM_CACHE_PAYLOAD_BYTES,
        )
    }
}

impl ApplicationIconCache {
    /// # Panics
    /// When the bounds cannot hold one icon.
    pub fn new(maximum_entries: usize, maximum_payload_bytes: usize) -> Self {
        assert!(
            maximum_entries > 0,
            "an icon cache holds at least one entry"
        );
        assert!(
            maximum_payload_bytes >= ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES,
            "an icon cache holds at least one icon of the largest size"
        );
        Self {
            maximum_entries,
            maximum_payload_bytes,
            entries: HashMap::new(),
            latest_keys: HashMap::new(),
            insertion_order: Vec::new(),
            stored_payload_bytes: 0,
        }
    }

    pub fn count(&self) -> usize {
        self.entries.len()
    }

    pub fn total_payload_bytes(&self) -> usize {
        self.stored_payload_bytes
    }

    pub fn value(&self, key: &ApplicationIconCacheKey) -> Option<&ApplicationIcon> {
        self.entries.get(key)
    }

    pub fn insert(
        &mut self,
        icon: ApplicationIcon,
        key: ApplicationIconCacheKey,
    ) -> TrailResult<()> {
        if icon.descriptor.application_id != key.application_id {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application icon cache key does not match its payload.",
            ));
        }
        let identity = (key.device_id.clone(), key.application_id.clone());
        if let Some(previous) = self.latest_keys.get(&identity).cloned()
            && previous != key
        {
            self.remove(&previous);
        }
        if self.entries.contains_key(&key) {
            self.remove(&key);
        }
        self.stored_payload_bytes += icon.descriptor.byte_count;
        self.entries.insert(key.clone(), icon);
        self.latest_keys.insert(identity, key.clone());
        self.insertion_order.push(key);
        self.evict_to_bounds();
        Ok(())
    }

    pub fn invalidate(&mut self, device_id: &DeviceId, application_id: &str) {
        let identity = (device_id.clone(), application_id.to_owned());
        if let Some(key) = self.latest_keys.get(&identity).cloned() {
            self.remove(&key);
        }
    }

    pub fn remove_all(&mut self) {
        self.entries = HashMap::new();
        self.latest_keys = HashMap::new();
        self.insertion_order = Vec::new();
        self.stored_payload_bytes = 0;
    }

    fn evict_to_bounds(&mut self) {
        while self.entries.len() > self.maximum_entries
            || self.stored_payload_bytes > self.maximum_payload_bytes
        {
            let Some(oldest) = self.insertion_order.first().cloned() else {
                break;
            };
            self.remove(&oldest);
        }
    }

    fn remove(&mut self, key: &ApplicationIconCacheKey) {
        self.insertion_order.retain(|other| other != key);
        let Some(icon) = self.entries.remove(key) else {
            return;
        };
        self.stored_payload_bytes -= icon.descriptor.byte_count;
        let identity = (key.device_id.clone(), key.application_id.clone());
        if self.latest_keys.get(&identity) == Some(key) {
            self.latest_keys.remove(&identity);
        }
    }
}
