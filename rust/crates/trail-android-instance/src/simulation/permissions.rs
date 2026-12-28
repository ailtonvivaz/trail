//! Only the intersection of the APK's declarations and Android's known runtime
//! permission groups can be changed. Values from the app are never commands.
use crate::Channel;
use std::collections::{BTreeMap, HashSet};
use trail_android_tools::{AndroidRuntimePermission, AndroidRuntimePermissionParser as Parser};
use trail_base::TrailResult;
use trail_instance::{PermissionChange, invalid_reply, unavailable, uncertain};
use trail_tools::{AppPermission, AppPermissionsProviderPayload, PermissionKind as Kind, PermissionStatus as Status};

struct State {
    granted: HashSet<String>,
    waiting: HashSet<String>,
}

impl State {
    fn parse(text: &str) -> TrailResult<Self> {
        fn list(value: &str) -> TrailResult<HashSet<String>> {
            if value == "none" {
                return Ok(HashSet::new());
            }
            value
                .split(", ")
                .map(|name| {
                    if name.is_empty()
                        || name.len() > 256
                        || !name.bytes().all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
                    {
                        return Err(invalid_reply("android_permission_name"));
                    }
                    Ok(if name.contains('.') { name.to_owned() } else { format!("android.permission.{name}") })
                })
                .collect()
        }
        let (pending, granted) = text
            .strip_prefix("waiting: ")
            .and_then(|s| s.split_once("; granted: "))
            .ok_or_else(|| invalid_reply("android_permission_report"))?;
        Ok(Self { granted: list(granted)?, waiting: list(pending)? })
    }

    fn payload(&self, app: &str, declarations: &[String]) -> AppPermissionsProviderPayload {
        let mut by_kind = BTreeMap::new();
        for name in declarations {
            let Some(kind) = Parser::kind(name) else { continue };
            let pending = self.waiting.contains(name);
            by_kind.entry(kind).or_insert_with(Vec::new).push(AndroidRuntimePermission::new(
                name,
                self.granted.contains(name),
                if pending { "" } else { "USER_SET" },
            ));
        }
        let entries = by_kind
            .into_iter()
            .map(|(kind, items)| {
                let status = Parser::fold(kind, &items);
                let names = items.into_iter().map(|p| p.name).collect::<Vec<_>>();
                let mut choices = vec![Status::Denied];
                if kind == Kind::Location {
                    for (suffix, choice) in [
                        ("ACCESS_COARSE_LOCATION", Status::GrantedApproximate),
                        ("ACCESS_FINE_LOCATION", Status::Granted),
                        ("ACCESS_BACKGROUND_LOCATION", Status::GrantedAlways),
                    ] {
                        if names.iter().any(|name| name.ends_with(suffix)) {
                            choices.push(choice);
                        }
                    }
                } else {
                    choices.push(Status::Granted);
                }
                AppPermission::new(kind, status, choices, names, Default::default(), None)
            })
            .collect();
        AppPermissionsProviderPayload::new(app, entries, None)
    }
}

async fn read(channel: &mut Channel) -> TrailResult<State> {
    State::parse(&channel.command("permission status").await?)
}

pub(super) async fn perform(
    channel: &mut Channel,
    app: &str,
    declarations: &[String],
    change: Option<PermissionChange>,
) -> TrailResult<AppPermissionsProviderPayload> {
    let state = read(channel).await?;
    let payload = state.payload(app, declarations);
    match change {
        None => return Ok(payload),
        Some(PermissionChange::Reset) => channel.input("permission reset").await?,
        Some(PermissionChange::Set(kind, status)) => {
            let target = payload
                .permissions
                .iter()
                .find(|p| p.kind == kind && p.settable_statuses.contains(&status))
                .ok_or_else(|| unavailable("permission_status"))?;
            let names = &target.native_identifiers;
            let grant = |name: &str| match status {
                Status::GrantedApproximate => name.ends_with("ACCESS_COARSE_LOCATION"),
                Status::Granted => !name.ends_with("ACCESS_BACKGROUND_LOCATION"),
                Status::GrantedAlways => true,
                _ => false,
            };
            if state.waiting.iter().any(|name| names.contains(name)) {
                // Responding to the prompt affects its whole request. Never answer for another group.
                let answer = status != Status::Denied;
                if !state.waiting.iter().all(|name| names.contains(name) && grant(name) == answer) {
                    return Err(unavailable("permission_group_prompt"));
                }
                channel.input(if answer { "permission allow" } else { "permission deny" }).await?;
            }
            let (allow, deny): (Vec<_>, Vec<_>) = names.iter().map(String::as_str).partition(|name| grant(name));
            if !deny.is_empty() {
                channel.input(&format!("permission revoke {}", deny.join(" "))).await?;
            }
            if !allow.is_empty() {
                channel.input(&format!("permission grant {}", allow.join(" "))).await?;
            }
        }
    }
    let state = read(channel).await?;
    if matches!(change, Some(PermissionChange::Reset)) && !state.granted.is_empty() {
        return Err(uncertain());
    }
    Ok(state.payload(app, declarations))
}
