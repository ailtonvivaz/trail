//! App permissions.

use trail_api as api;
use trail_base::TrailResult;
use trail_tools::{AppPermissionsResult, PermissionChangeImpact, PermissionKind, PermissionStatus};

use crate::core::{exact_int, metadata};

pub fn permission_kind(source: api::PermissionKind) -> PermissionKind {
    use PermissionKind as To;
    use api::PermissionKind as From;
    match source {
        From::Location => To::Location,
        From::Camera => To::Camera,
        From::Microphone => To::Microphone,
        From::Photos => To::Photos,
        From::Contacts => To::Contacts,
        From::Calendar => To::Calendar,
        From::Reminders => To::Reminders,
        From::Motion => To::Motion,
        From::MediaLibrary => To::MediaLibrary,
        From::Siri => To::Siri,
        From::Notifications => To::Notifications,
        From::Tracking => To::Tracking,
        From::Bluetooth => To::Bluetooth,
        From::SpeechRecognition => To::SpeechRecognition,
        From::Faceid => To::FaceId,
        From::Health => To::Health,
        From::LocalNetwork => To::LocalNetwork,
        From::Phone => To::Phone,
        From::Sms => To::Sms,
        From::Storage => To::Storage,
        From::Sensors => To::Sensors,
        From::NearbyDevices => To::NearbyDevices,
        From::Unknown => To::Unknown,
    }
}

pub fn permission_kind_wire(source: PermissionKind) -> api::PermissionKind {
    use PermissionKind as From;
    use api::PermissionKind as To;
    match source {
        From::Location => To::Location,
        From::Camera => To::Camera,
        From::Microphone => To::Microphone,
        From::Photos => To::Photos,
        From::Contacts => To::Contacts,
        From::Calendar => To::Calendar,
        From::Reminders => To::Reminders,
        From::Motion => To::Motion,
        From::MediaLibrary => To::MediaLibrary,
        From::Siri => To::Siri,
        From::Notifications => To::Notifications,
        From::Tracking => To::Tracking,
        From::Bluetooth => To::Bluetooth,
        From::SpeechRecognition => To::SpeechRecognition,
        From::FaceId => To::Faceid,
        From::Health => To::Health,
        From::LocalNetwork => To::LocalNetwork,
        From::Phone => To::Phone,
        From::Sms => To::Sms,
        From::Storage => To::Storage,
        From::Sensors => To::Sensors,
        From::NearbyDevices => To::NearbyDevices,
        From::Unknown => To::Unknown,
    }
}

same_names!(pub fn permission_status(api::PermissionStatus) -> PermissionStatus {
    NotDetermined, Denied, Granted, GrantedWhileUsing, GrantedAlways, GrantedLimited,
    GrantedApproximate, Mixed, Unknown,
});
same_names!(pub fn permission_status_wire(PermissionStatus) -> api::PermissionStatus {
    NotDetermined, Denied, Granted, GrantedWhileUsing, GrantedAlways, GrantedLimited,
    GrantedApproximate, Mixed, Unknown,
});
same_names!(fn impact_wire(PermissionChangeImpact) -> api::PermissionChangeImpact {
    None, AppRestart, SpringboardRestart,
});

pub fn app_permissions(
    source: &AppPermissionsResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AppPermissionsResponse> {
    Ok(api::AppPermissionsResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        bundle_id: source.bundle_id.clone(),
        permissions: source
            .permissions
            .iter()
            .map(|permission| {
                let mut impacts: Vec<_> = permission.impacts.iter().collect();
                impacts.sort_by_key(|(status, _)| permission_status_wire(**status).as_str());
                api::AppPermission {
                    kind: permission_kind_wire(permission.kind),
                    label: permission.label.clone(),
                    status: permission_status_wire(permission.status),
                    settable_statuses: permission
                        .settable_statuses
                        .iter()
                        .copied()
                        .map(permission_status_wire)
                        .collect(),
                    native_identifiers: permission.native_identifiers.clone(),
                    impacts: impacts
                        .into_iter()
                        .map(|(status, impact)| api::PermissionImpact {
                            status: permission_status_wire(*status),
                            impact: impact_wire(*impact),
                        })
                        .collect(),
                    note: permission.note.clone(),
                }
            })
            .collect(),
        note: source.note.clone(),
        metadata: metadata(correlation_id, version),
    })
}
