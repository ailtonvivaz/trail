use super::Inner;
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::{PermissionChange, invalid_reply, unavailable, uncertain};
use trail_tools::{AppPermission, AppPermissionsProviderPayload, PermissionKind as Kind, PermissionStatus as Status};

const SERVICES: &[(Kind, &str)] = &[
    (Kind::Camera, "camera"),
    (Kind::Microphone, "microphone"),
    (Kind::Photos, "photos"),
    (Kind::Contacts, "contacts"),
    (Kind::Calendar, "calendar"),
    (Kind::Reminders, "reminders"),
    (Kind::Location, "location"),
    (Kind::Motion, "motion"),
    (Kind::Notifications, "notifications"),
    (Kind::Tracking, "tracking"),
    (Kind::SpeechRecognition, "speech"),
];

fn choices(kind: Kind) -> Vec<(Status, &'static str)> {
    use Status::*;
    let mut choices = vec![(NotDetermined, "undetermined"), (Denied, "denied")];
    if kind == Kind::Location {
        choices.extend([
            (GrantedWhileUsing, "granted"),
            (GrantedAlways, "always"),
            (GrantedApproximate, "granted_approximate"),
        ]);
    } else {
        choices.push((Granted, "granted"));
        if matches!(kind, Kind::Photos | Kind::Contacts | Kind::Calendar) {
            choices.push((GrantedLimited, "limited"));
        }
    }
    choices
}

fn read(app: &str, reply: &Value) -> TrailResult<AppPermissionsProviderPayload> {
    let states = reply["states"].as_object().ok_or_else(|| invalid_reply("permission_states"))?;
    let mut permissions = Vec::new();
    for &(kind, key) in SERVICES {
        let Some(raw) = states.get(key) else { continue };
        let values = choices(kind);
        let status = match (kind, raw.as_str()) {
            (Kind::Location, Some("once")) => Status::GrantedWhileUsing,
            (Kind::Notifications, Some("provisional")) => Status::GrantedLimited,
            _ => values.iter().find(|(_, name)| raw == *name).map_or(Status::Unknown, |(status, _)| *status),
        };
        let statuses = values.into_iter().map(|(status, _)| status).collect();
        permissions.push(AppPermission::new(kind, status, statuses, vec![key.to_owned()], Default::default(), None));
    }
    if permissions.is_empty() {
        return Err(invalid_reply("permission_services"));
    }
    Ok(AppPermissionsProviderPayload::new(app, permissions, None))
}

pub(super) async fn perform(
    inner: &Arc<Inner>,
    change: Option<PermissionChange>,
) -> TrailResult<AppPermissionsProviderPayload> {
    if let Some(change) = change {
        let (name, value) = match change {
            PermissionChange::Set(kind, status) => {
                let (_, name) =
                    SERVICES.iter().find(|(k, _)| *k == kind).ok_or_else(|| unavailable("set_permission"))?;
                let (_, value) = choices(kind)
                    .into_iter()
                    .find(|(s, _)| *s == status)
                    .ok_or_else(|| unavailable("permission_status"))?;
                (*name, value)
            }
            PermissionChange::Reset => ("*", "undetermined"),
        };
        inner.mutate("permission", json!({"name":name,"value":value})).await?;
    }
    let reply = inner.read("permissions").await?;
    let result = read(&inner.app, &reply)?;
    if matches!(change, Some(PermissionChange::Reset))
        && (reply["next"] != "undetermined" || result.permissions.iter().any(|p| p.status != Status::NotDetermined))
    {
        return Err(uncertain());
    }
    Ok(result)
}
