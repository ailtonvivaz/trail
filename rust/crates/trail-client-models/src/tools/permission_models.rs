//! An app's permissions and what can be changed about them.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::{ResponseMetadata, TrailClientError, TrailClientErrorCode, TrailErrorDetail};
use crate::{invalid_output, is_canonical_identifier, wire_metadata};

/// Ordered by its wire value.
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
    pub const ALL: &'static [Self] = &[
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

    pub fn as_str(&self) -> &'static str {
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
        Self::ALL.iter().copied().find(|kind| kind.as_str() == raw)
    }

    pub fn label(&self) -> &'static str {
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

impl std::fmt::Display for PermissionKind {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.as_str())
    }
}

crate::wire_enum! {
    PermissionStatus {
        NotDetermined => "not_determined",
        Denied => "denied",
        Granted => "granted",
        GrantedWhileUsing => "granted_while_using",
        GrantedAlways => "granted_always",
        GrantedLimited => "granted_limited",
        GrantedApproximate => "granted_approximate",
        Mixed => "mixed",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    PermissionChangeImpact {
        None => "none",
        AppRestart => "app-restart",
        SpringboardRestart => "springboard-restart",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppPermission {
    pub kind: PermissionKind,
    pub label: String,
    pub status: PermissionStatus,
    #[serde(rename = "settableStatuses")]
    pub settable_statuses: Vec<PermissionStatus>,
    #[serde(rename = "nativeIdentifiers")]
    pub native_identifiers: Vec<String>,
    #[serde(serialize_with = "encode_impacts", deserialize_with = "decode_impacts")]
    pub impacts: BTreeMap<PermissionStatus, PermissionChangeImpact>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl AppPermission {
    /// The label is the kind's.
    pub fn new(
        kind: PermissionKind,
        status: PermissionStatus,
        settable_statuses: Vec<PermissionStatus>,
        native_identifiers: Vec<String>,
        impacts: BTreeMap<PermissionStatus, PermissionChangeImpact>,
        note: Option<String>,
    ) -> Self {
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

#[derive(Serialize, Deserialize)]
struct EncodedImpact {
    status: PermissionStatus,
    impact: PermissionChangeImpact,
}

/// A list ordered by the status's wire value.
fn encode_impacts<S: Serializer>(
    impacts: &BTreeMap<PermissionStatus, PermissionChangeImpact>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    let mut list: Vec<EncodedImpact> = impacts
        .iter()
        .map(|(&status, &impact)| EncodedImpact { status, impact })
        .collect();
    list.sort_by_key(|impact| impact.status.as_str());
    list.serialize(serializer)
}

fn decode_impacts<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<BTreeMap<PermissionStatus, PermissionChangeImpact>, D::Error> {
    let mut impacts = BTreeMap::new();
    for impact in Vec::<EncodedImpact>::deserialize(deserializer)? {
        if impacts.insert(impact.status, impact.impact).is_some() {
            return Err(serde::de::Error::custom(
                "Permission impacts must have unique statuses.",
            ));
        }
    }
    Ok(impacts)
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppPermissionsResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "bundleID")]
    pub bundle_id: String,
    pub permissions: Vec<AppPermission>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub metadata: ResponseMetadata,
}

/// What a permission request must satisfy before it is sent.
pub struct PermissionContract;

impl PermissionContract {
    pub fn validate_bundle_id(bundle_id: &str) -> Result<(), TrailClientError> {
        let allowed = |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-');
        if !bundle_id.is_empty() && bundle_id.len() <= 255 && bundle_id.chars().all(allowed) {
            return Ok(());
        }
        Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "Bundle identifier may contain only letters, digits, dot, hyphen, and underscore.",
        )
        .with_details(vec![TrailErrorDetail::new("field", "bundleId")]))
    }
}

// Reading the wire.

impl From<trail_api::PermissionKind> for PermissionKind {
    fn from(source: trail_api::PermissionKind) -> Self {
        match source {
            trail_api::PermissionKind::Location => Self::Location,
            trail_api::PermissionKind::Camera => Self::Camera,
            trail_api::PermissionKind::Microphone => Self::Microphone,
            trail_api::PermissionKind::Photos => Self::Photos,
            trail_api::PermissionKind::Contacts => Self::Contacts,
            trail_api::PermissionKind::Calendar => Self::Calendar,
            trail_api::PermissionKind::Reminders => Self::Reminders,
            trail_api::PermissionKind::Motion => Self::Motion,
            trail_api::PermissionKind::MediaLibrary => Self::MediaLibrary,
            trail_api::PermissionKind::Siri => Self::Siri,
            trail_api::PermissionKind::Notifications => Self::Notifications,
            trail_api::PermissionKind::Tracking => Self::Tracking,
            trail_api::PermissionKind::Bluetooth => Self::Bluetooth,
            trail_api::PermissionKind::SpeechRecognition => Self::SpeechRecognition,
            trail_api::PermissionKind::Faceid => Self::FaceId,
            trail_api::PermissionKind::Health => Self::Health,
            trail_api::PermissionKind::LocalNetwork => Self::LocalNetwork,
            trail_api::PermissionKind::Phone => Self::Phone,
            trail_api::PermissionKind::Sms => Self::Sms,
            trail_api::PermissionKind::Storage => Self::Storage,
            trail_api::PermissionKind::Sensors => Self::Sensors,
            trail_api::PermissionKind::NearbyDevices => Self::NearbyDevices,
            trail_api::PermissionKind::Unknown => Self::Unknown,
        }
    }
}

impl From<PermissionKind> for trail_api::PermissionKind {
    fn from(source: PermissionKind) -> Self {
        match source {
            PermissionKind::Location => Self::Location,
            PermissionKind::Camera => Self::Camera,
            PermissionKind::Microphone => Self::Microphone,
            PermissionKind::Photos => Self::Photos,
            PermissionKind::Contacts => Self::Contacts,
            PermissionKind::Calendar => Self::Calendar,
            PermissionKind::Reminders => Self::Reminders,
            PermissionKind::Motion => Self::Motion,
            PermissionKind::MediaLibrary => Self::MediaLibrary,
            PermissionKind::Siri => Self::Siri,
            PermissionKind::Notifications => Self::Notifications,
            PermissionKind::Tracking => Self::Tracking,
            PermissionKind::Bluetooth => Self::Bluetooth,
            PermissionKind::SpeechRecognition => Self::SpeechRecognition,
            PermissionKind::FaceId => Self::Faceid,
            PermissionKind::Health => Self::Health,
            PermissionKind::LocalNetwork => Self::LocalNetwork,
            PermissionKind::Phone => Self::Phone,
            PermissionKind::Sms => Self::Sms,
            PermissionKind::Storage => Self::Storage,
            PermissionKind::Sensors => Self::Sensors,
            PermissionKind::NearbyDevices => Self::NearbyDevices,
            PermissionKind::Unknown => Self::Unknown,
        }
    }
}

impl From<trail_api::PermissionStatus> for PermissionStatus {
    fn from(source: trail_api::PermissionStatus) -> Self {
        match source {
            trail_api::PermissionStatus::NotDetermined => Self::NotDetermined,
            trail_api::PermissionStatus::Denied => Self::Denied,
            trail_api::PermissionStatus::Granted => Self::Granted,
            trail_api::PermissionStatus::GrantedWhileUsing => Self::GrantedWhileUsing,
            trail_api::PermissionStatus::GrantedAlways => Self::GrantedAlways,
            trail_api::PermissionStatus::GrantedLimited => Self::GrantedLimited,
            trail_api::PermissionStatus::GrantedApproximate => Self::GrantedApproximate,
            trail_api::PermissionStatus::Mixed => Self::Mixed,
            trail_api::PermissionStatus::Unknown => Self::Unknown,
        }
    }
}

impl From<PermissionStatus> for trail_api::PermissionStatus {
    fn from(source: PermissionStatus) -> Self {
        match source {
            PermissionStatus::NotDetermined => Self::NotDetermined,
            PermissionStatus::Denied => Self::Denied,
            PermissionStatus::Granted => Self::Granted,
            PermissionStatus::GrantedWhileUsing => Self::GrantedWhileUsing,
            PermissionStatus::GrantedAlways => Self::GrantedAlways,
            PermissionStatus::GrantedLimited => Self::GrantedLimited,
            PermissionStatus::GrantedApproximate => Self::GrantedApproximate,
            PermissionStatus::Mixed => Self::Mixed,
            PermissionStatus::Unknown => Self::Unknown,
        }
    }
}

impl From<trail_api::PermissionChangeImpact> for PermissionChangeImpact {
    fn from(source: trail_api::PermissionChangeImpact) -> Self {
        match source {
            trail_api::PermissionChangeImpact::None => Self::None,
            trail_api::PermissionChangeImpact::AppRestart => Self::AppRestart,
            trail_api::PermissionChangeImpact::SpringboardRestart => Self::SpringboardRestart,
        }
    }
}

fn precedes(left: &AppPermission, right: &AppPermission) -> bool {
    (&left.label, left.kind, &left.native_identifiers)
        < (&right.label, right.kind, &right.native_identifiers)
}

impl TryFrom<trail_api::AppPermissionsResponse> for AppPermissionsResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::AppPermissionsResponse) -> Result<Self, TrailClientError> {
        let generation = u64::try_from(source.generation)
            .ok()
            .filter(|&generation| {
                generation > 0
                    && is_canonical_identifier(&source.device_id)
                    && is_canonical_identifier(&source.session_id)
            })
            .ok_or_else(|| invalid_output("appPermissions.identity"))?;
        PermissionContract::validate_bundle_id(&source.bundle_id)
            .map_err(|_| invalid_output("appPermissions.bundleId"))?;
        let mut seen_kinds = BTreeSet::new();
        let mut seen_identifiers = BTreeSet::new();
        let mut permissions = Vec::with_capacity(source.permissions.len());
        for wire in source.permissions {
            let kind = PermissionKind::from(wire.kind);
            if wire.label != kind.label()
                || !(kind == PermissionKind::Unknown || seen_kinds.insert(kind))
            {
                return Err(invalid_output("appPermissions.permission"));
            }
            let settable: Vec<PermissionStatus> = wire
                .settable_statuses
                .into_iter()
                .map(PermissionStatus::from)
                .collect();
            let identifiers = &wire.native_identifiers;
            if settable.iter().collect::<BTreeSet<_>>().len() != settable.len()
                || !identifiers.is_sorted()
                || identifiers.iter().collect::<BTreeSet<_>>().len() != identifiers.len()
                || !identifiers
                    .iter()
                    .all(|identifier| seen_identifiers.insert(identifier.clone()))
            {
                return Err(invalid_output("appPermissions.permissionCatalog"));
            }
            let mut impacts = BTreeMap::new();
            for impact in wire.impacts {
                let target = PermissionStatus::from(impact.status);
                if !settable.contains(&target)
                    || impacts.insert(target, impact.impact.into()).is_some()
                {
                    return Err(invalid_output("appPermissions.impacts"));
                }
            }
            if kind == PermissionKind::Unknown
                && !(identifiers.len() == 1 && settable.is_empty() && impacts.is_empty())
            {
                return Err(invalid_output("appPermissions.unknownPermission"));
            }
            permissions.push(AppPermission::new(
                kind,
                wire.status.into(),
                settable,
                wire.native_identifiers,
                impacts,
                wire.note,
            ));
        }
        if permissions
            .windows(2)
            .any(|pair| precedes(&pair[1], &pair[0]))
        {
            return Err(invalid_output("appPermissions.order"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            bundle_id: source.bundle_id,
            permissions,
            note: source.note,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn permission(
        kind: trail_api::PermissionKind,
        label: &str,
        status: trail_api::PermissionStatus,
        native: &str,
    ) -> trail_api::AppPermission {
        trail_api::AppPermission {
            kind,
            label: label.to_owned(),
            status,
            settable_statuses: Vec::new(),
            native_identifiers: vec![native.to_owned()],
            impacts: Vec::new(),
            note: None,
        }
    }

    fn response(permissions: Vec<trail_api::AppPermission>) -> trail_api::AppPermissionsResponse {
        trail_api::AppPermissionsResponse {
            device_id: "android-emulator:fixture".to_owned(),
            session_id: "session".to_owned(),
            generation: 1,
            bundle_id: "com.example.app".to_owned(),
            permissions,
            note: None,
            metadata: trail_api::ResponseMetadata {
                protocol_version: trail_api::ProtocolVersion { major: 0, minor: 1 },
                correlation_id: "corr".to_owned(),
            },
        }
    }

    #[test]
    fn android_catalogs_keep_distinct_read_only_unknown_permissions() {
        use trail_api::PermissionKind as Kind;
        use trail_api::PermissionStatus as Status;
        let result = AppPermissionsResult::try_from(response(vec![
            permission(
                Kind::Camera,
                "Camera",
                Status::Granted,
                "android.permission.CAMERA",
            ),
            permission(
                Kind::Unknown,
                "Unknown",
                Status::Denied,
                "android.permission.ALPHA",
            ),
            permission(
                Kind::Unknown,
                "Unknown",
                Status::Granted,
                "android.permission.ZETA",
            ),
        ]))
        .unwrap();
        let kinds: Vec<_> = result.permissions.iter().map(|p| p.kind).collect();
        assert_eq!(
            kinds,
            [
                PermissionKind::Camera,
                PermissionKind::Unknown,
                PermissionKind::Unknown
            ]
        );
        assert_eq!(
            result.permissions[1].native_identifiers,
            ["android.permission.ALPHA"]
        );
        assert_eq!(result.permissions[1].status, PermissionStatus::Denied);
        assert_eq!(result.permissions[2].status, PermissionStatus::Granted);
    }

    #[test]
    fn canonical_kinds_and_native_identifiers_stay_unique() {
        use trail_api::PermissionKind as Kind;
        use trail_api::PermissionStatus as Status;
        let twice_camera = response(vec![
            permission(
                Kind::Camera,
                "Camera",
                Status::Granted,
                "android.permission.CAMERA",
            ),
            permission(
                Kind::Camera,
                "Camera",
                Status::Granted,
                "android.permission.CAMERA_2",
            ),
        ]);
        let aliased = response(vec![
            permission(
                Kind::Unknown,
                "Unknown",
                Status::Granted,
                "android.permission.CUSTOM",
            ),
            permission(
                Kind::Unknown,
                "Unknown",
                Status::Granted,
                "android.permission.CUSTOM",
            ),
        ]);
        assert!(AppPermissionsResult::try_from(twice_camera).is_err());
        assert!(AppPermissionsResult::try_from(aliased).is_err());
    }

    #[test]
    fn impacts_are_written_as_a_list_ordered_by_status() {
        let permission = AppPermission::new(
            PermissionKind::Camera,
            PermissionStatus::Denied,
            vec![PermissionStatus::Granted, PermissionStatus::Denied],
            Vec::new(),
            BTreeMap::from([
                (PermissionStatus::Granted, PermissionChangeImpact::None),
                (PermissionStatus::Denied, PermissionChangeImpact::AppRestart),
            ]),
            None,
        );
        let printed = serde_json::to_value(&permission).unwrap();
        assert_eq!(
            printed["impacts"],
            serde_json::json!([
                {"status": "denied", "impact": "app-restart"},
                {"status": "granted", "impact": "none"}
            ])
        );
        assert!(printed.get("note").is_none());
        assert_eq!(
            serde_json::from_value::<AppPermission>(printed.clone()).unwrap(),
            permission
        );
        let mut repeated = printed;
        repeated["impacts"][1]["status"] = "denied".into();
        assert!(serde_json::from_value::<AppPermission>(repeated).is_err());
    }
}
