//! Application permissions: kinds, statuses and the results of reading and changing them.

use std::collections::HashMap;

use serde::{Deserialize, Serialize, Serializer, ser::SerializeSeq};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PermissionKind {
    #[serde(rename = "location")]
    Location,
    #[serde(rename = "camera")]
    Camera,
    #[serde(rename = "microphone")]
    Microphone,
    #[serde(rename = "photos")]
    Photos,
    #[serde(rename = "contacts")]
    Contacts,
    #[serde(rename = "calendar")]
    Calendar,
    #[serde(rename = "reminders")]
    Reminders,
    #[serde(rename = "motion")]
    Motion,
    #[serde(rename = "media-library")]
    MediaLibrary,
    #[serde(rename = "siri")]
    Siri,
    #[serde(rename = "notifications")]
    Notifications,
    #[serde(rename = "tracking")]
    Tracking,
    #[serde(rename = "bluetooth")]
    Bluetooth,
    #[serde(rename = "speech-recognition")]
    SpeechRecognition,
    #[serde(rename = "faceid")]
    FaceId,
    #[serde(rename = "health")]
    Health,
    #[serde(rename = "local-network")]
    LocalNetwork,
    #[serde(rename = "phone")]
    Phone,
    #[serde(rename = "sms")]
    Sms,
    #[serde(rename = "storage")]
    Storage,
    #[serde(rename = "sensors")]
    Sensors,
    #[serde(rename = "nearby-devices")]
    NearbyDevices,
    #[serde(rename = "unknown")]
    Unknown,
}

impl PermissionKind {
    pub const ALL: [Self; 23] = [
        Self::Location,
        Self::Camera,
        Self::Microphone,
        Self::Photos,
        Self::Contacts,
        Self::Calendar,
        Self::Reminders,
        Self::Motion,
        Self::MediaLibrary,
        Self::Siri,
        Self::Notifications,
        Self::Tracking,
        Self::Bluetooth,
        Self::SpeechRecognition,
        Self::FaceId,
        Self::Health,
        Self::LocalNetwork,
        Self::Phone,
        Self::Sms,
        Self::Storage,
        Self::Sensors,
        Self::NearbyDevices,
        Self::Unknown,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Location => "location",
            Self::Camera => "camera",
            Self::Microphone => "microphone",
            Self::Photos => "photos",
            Self::Contacts => "contacts",
            Self::Calendar => "calendar",
            Self::Reminders => "reminders",
            Self::Motion => "motion",
            Self::MediaLibrary => "media-library",
            Self::Siri => "siri",
            Self::Notifications => "notifications",
            Self::Tracking => "tracking",
            Self::Bluetooth => "bluetooth",
            Self::SpeechRecognition => "speech-recognition",
            Self::FaceId => "faceid",
            Self::Health => "health",
            Self::LocalNetwork => "local-network",
            Self::Phone => "phone",
            Self::Sms => "sms",
            Self::Storage => "storage",
            Self::Sensors => "sensors",
            Self::NearbyDevices => "nearby-devices",
            Self::Unknown => "unknown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Location => "Location",
            Self::Camera => "Camera",
            Self::Microphone => "Microphone",
            Self::Photos => "Photos",
            Self::Contacts => "Contacts",
            Self::Calendar => "Calendar",
            Self::Reminders => "Reminders",
            Self::Motion => "Motion & Fitness",
            Self::MediaLibrary => "Media Library",
            Self::Siri => "Siri",
            Self::Notifications => "Notifications",
            Self::Tracking => "Tracking",
            Self::Bluetooth => "Bluetooth",
            Self::SpeechRecognition => "Speech Recognition",
            Self::FaceId => "Face ID",
            Self::Health => "Health",
            Self::LocalNetwork => "Local Network",
            Self::Phone => "Phone",
            Self::Sms => "SMS",
            Self::Storage => "Storage",
            Self::Sensors => "Sensors",
            Self::NearbyDevices => "Nearby Devices",
            Self::Unknown => "Unknown",
        }
    }
}

/// Ordered by the wire spelling.
impl Ord for PermissionKind {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_str().cmp(other.as_str())
    }
}

impl PartialOrd for PermissionKind {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PermissionStatus {
    NotDetermined,
    Denied,
    Granted,
    GrantedWhileUsing,
    GrantedAlways,
    GrantedLimited,
    GrantedApproximate,
    Mixed,
    Unknown,
}

impl PermissionStatus {
    pub const ALL: [Self; 9] = [
        Self::NotDetermined,
        Self::Denied,
        Self::Granted,
        Self::GrantedWhileUsing,
        Self::GrantedAlways,
        Self::GrantedLimited,
        Self::GrantedApproximate,
        Self::Mixed,
        Self::Unknown,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::NotDetermined => "not_determined",
            Self::Denied => "denied",
            Self::Granted => "granted",
            Self::GrantedWhileUsing => "granted_while_using",
            Self::GrantedAlways => "granted_always",
            Self::GrantedLimited => "granted_limited",
            Self::GrantedApproximate => "granted_approximate",
            Self::Mixed => "mixed",
            Self::Unknown => "unknown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PermissionChangeImpact {
    #[serde(rename = "none")]
    None,
    #[serde(rename = "app-restart")]
    AppRestart,
    #[serde(rename = "springboard-restart")]
    SpringboardRestart,
}

impl PermissionChangeImpact {
    pub const ALL: [Self; 3] = [Self::None, Self::AppRestart, Self::SpringboardRestart];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::AppRestart => "app-restart",
            Self::SpringboardRestart => "springboard-restart",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A map keyed by status is written as a flat list of alternating keys and values, which is how
/// every Trail client writes and reads it.
mod impacts {
    use super::*;
    use serde::de::{Deserializer, Error, SeqAccess, Visitor};

    pub(super) fn serialize<S: Serializer>(
        impacts: &HashMap<PermissionStatus, PermissionChangeImpact>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        let mut pairs: Vec<_> = impacts.iter().collect();
        pairs.sort_by_key(|(status, _)| status.as_str());
        let mut sequence = serializer.serialize_seq(Some(pairs.len() * 2))?;
        for (status, impact) in pairs {
            sequence.serialize_element(status)?;
            sequence.serialize_element(impact)?;
        }
        sequence.end()
    }

    struct Pairs;

    impl<'de> Visitor<'de> for Pairs {
        type Value = HashMap<PermissionStatus, PermissionChangeImpact>;

        fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            formatter.write_str("alternating permission statuses and impacts")
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut sequence: A) -> Result<Self::Value, A::Error> {
            let mut impacts = HashMap::new();
            while let Some(status) = sequence.next_element::<PermissionStatus>()? {
                let impact = sequence
                    .next_element()?
                    .ok_or_else(|| A::Error::custom("a permission status without its impact"))?;
                impacts.insert(status, impact);
            }
            Ok(impacts)
        }
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<HashMap<PermissionStatus, PermissionChangeImpact>, D::Error> {
        deserializer.deserialize_seq(Pairs)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct AppPermission {
    pub kind: PermissionKind,
    pub label: String,
    pub status: PermissionStatus,
    pub settable_statuses: Vec<PermissionStatus>,
    pub native_identifiers: Vec<String>,
    #[serde(with = "impacts")]
    pub impacts: HashMap<PermissionStatus, PermissionChangeImpact>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl AppPermission {
    pub fn new(
        kind: PermissionKind,
        status: PermissionStatus,
        settable_statuses: Vec<PermissionStatus>,
        mut native_identifiers: Vec<String>,
        impacts: HashMap<PermissionStatus, PermissionChangeImpact>,
        note: Option<String>,
    ) -> Self {
        native_identifiers.sort();
        Self {
            kind,
            label: kind.label().to_owned(),
            status,
            settable_statuses,
            native_identifiers,
            impacts,
            note,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct AppPermissionsProviderPayload {
    pub bundle_id: String,
    pub permissions: Vec<AppPermission>,
    pub note: Option<String>,
}

impl AppPermissionsProviderPayload {
    pub fn new(
        bundle_id: impl Into<String>,
        mut permissions: Vec<AppPermission>,
        note: Option<String>,
    ) -> Self {
        permissions.sort_by(|lhs, rhs| {
            lhs.label
                .cmp(&rhs.label)
                .then_with(|| lhs.kind.cmp(&rhs.kind))
                .then_with(|| lhs.native_identifiers.cmp(&rhs.native_identifiers))
        });
        Self {
            bundle_id: bundle_id.into(),
            permissions,
            note,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppPermissionsResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "bundleID")]
    pub bundle_id: String,
    pub permissions: Vec<AppPermission>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionMutationResult {
    pub permissions: AppPermissionsResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<PermissionKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requested_status: Option<PermissionStatus>,
}

pub struct PermissionContract;

impl PermissionContract {
    pub fn validate(bundle_id: &str) -> TrailResult<()> {
        let allowed = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | '_');
        if bundle_id.is_empty() || bundle_id.len() > 255 || !bundle_id.chars().all(allowed) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Bundle identifier may contain only letters, digits, dot, hyphen, and underscore.",
            )
            .detail("field", "bundleId"));
        }
        Ok(())
    }
}
