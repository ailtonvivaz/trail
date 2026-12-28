//! Only the intersection of the APK's declarations and Android's known runtime
//! permission groups can be changed. Values from the app are never commands.
use crate::Channel;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use trail_android_tools::{AndroidRuntimePermission, AndroidRuntimePermissionParser as Parser};
use trail_base::TrailResult;
use trail_instance::{PermissionChange, invalid_reply, unavailable, uncertain};
use trail_tools::{AppPermissionsProviderPayload, PermissionKind as Kind, PermissionStatus as Status};

/// The engine reports grants and open prompts but no Android USER_SET flag.
/// Only a denial confirmed through this app's channel sets that flag. A new
/// request, grant or reset clears it. The decision survives a socket reconnect.
#[derive(Default)]
pub(crate) struct Decisions {
    denied: BTreeSet<Kind>,
}

impl Decisions {
    fn observe(&mut self, state: &State) {
        for name in state.waiting.iter().chain(&state.granted) {
            if let Some(kind) = Parser::kind(name) {
                self.denied.remove(&kind);
            }
        }
    }

    fn confirmed(&mut self, change: PermissionChange, state: &State) -> TrailResult<()> {
        match change {
            PermissionChange::Reset => {
                self.denied.clear();
                if !state.granted.is_empty() {
                    return Err(uncertain());
                }
            }
            PermissionChange::Set(kind, Status::Denied) => {
                self.denied.insert(kind);
            }
            PermissionChange::Set(kind, _) => {
                self.denied.remove(&kind);
            }
        }
        self.observe(state);
        Ok(())
    }
}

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

    fn payload(&self, app: &str, declarations: &[String], decisions: &Decisions) -> AppPermissionsProviderPayload {
        let mut by_kind = BTreeMap::new();
        for name in declarations {
            let Some(kind) = Parser::kind(name) else { continue };
            let denied = decisions.denied.contains(&kind) && !self.waiting.contains(name);
            by_kind.entry(kind).or_insert_with(Vec::new).push(AndroidRuntimePermission::new(
                name,
                self.granted.contains(name),
                if denied { "USER_SET" } else { "" },
            ));
        }
        let entries = by_kind
            .into_iter()
            .map(|(kind, items)| {
                let status = Parser::fold(kind, &items);
                let names = items.into_iter().map(|p| p.name).collect::<Vec<_>>();
                let mut choices = vec![Status::NotDetermined, Status::Denied];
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
                trail_instance::simulated_permission(kind, status, choices, names)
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
    decisions: &mut Decisions,
    change: Option<PermissionChange>,
) -> TrailResult<AppPermissionsProviderPayload> {
    let state = read(channel).await?;
    decisions.observe(&state);
    let payload = state.payload(app, declarations, decisions);
    let Some(change) = change else { return Ok(payload) };
    match change {
        PermissionChange::Reset => channel.input("permission reset").await?,
        PermissionChange::Set(kind, status) => {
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
            if status != Status::NotDetermined && state.waiting.iter().any(|name| names.contains(name)) {
                // Responding affects the whole request. Resetting a decision leaves the prompt open.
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
    decisions.confirmed(change, &state)?;
    Ok(state.payload(app, declarations, decisions))
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_tools::PermissionChangeImpact;

    #[test]
    fn ask_and_denied_are_distinct_even_when_the_engine_reports_no_grant() {
        let empty = State::parse("waiting: none; granted: none").unwrap();
        let granted = State::parse("waiting: none; granted: CAMERA").unwrap();
        let waiting = State::parse("waiting: CAMERA; granted: none").unwrap();
        let mut decisions = Decisions::default();
        let names = ["android.permission.CAMERA".to_owned(), "android.permission.RECORD_AUDIO".to_owned()];
        let status = |state: &State, choices: &Decisions, kind| {
            let payload = state.payload("com.example.app", &names, choices);
            let row = payload.permissions.iter().find(|p| p.kind == kind).unwrap();
            assert_eq!(row.settable_statuses, [Status::NotDetermined, Status::Denied, Status::Granted]);
            for choice in &row.settable_statuses {
                assert_eq!(row.impacts.get(choice), Some(&PermissionChangeImpact::None));
            }
            row.status
        };
        let deny = PermissionChange::Set(Kind::Camera, Status::Denied);
        assert_eq!(status(&empty, &decisions, Kind::Camera), Status::NotDetermined);
        decisions.confirmed(deny, &empty).unwrap();
        assert_eq!(status(&empty, &decisions, Kind::Camera), Status::Denied);
        assert_eq!(status(&empty, &decisions, Kind::Microphone), Status::NotDetermined);
        assert_eq!(status(&empty, &Decisions::default(), Kind::Camera), Status::NotDetermined);
        decisions.observe(&waiting);
        assert_eq!(status(&waiting, &decisions, Kind::Camera), Status::NotDetermined);
        decisions.confirmed(deny, &empty).unwrap();
        decisions.observe(&granted);
        assert_eq!(status(&granted, &decisions, Kind::Camera), Status::Granted);
        assert_eq!(status(&empty, &decisions, Kind::Camera), Status::NotDetermined);
        decisions.confirmed(deny, &empty).unwrap();
        decisions.confirmed(PermissionChange::Reset, &empty).unwrap();
        assert_eq!(status(&empty, &decisions, Kind::Camera), Status::NotDetermined);
        assert!(decisions.confirmed(PermissionChange::Reset, &granted).is_err());
    }
}
