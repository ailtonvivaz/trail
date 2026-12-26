use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{AppPermissionsResult, PermissionKind, PermissionStatus};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct PermissionsCommand;

impl PermissionsCommand {
    pub fn command() -> Command {
        Command::new("permissions")
            .about("Inspect or change application permissions on one device.")
            .subcommand(PermissionsCommandList::command())
            .subcommand(PermissionsCommandSet::command())
            .subcommand(PermissionsCommandReset::command())
    }
}

arguments! {
    pub struct PermissionsCommandList {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandList {
    pub fn command() -> Command {
        Command::new("list").about("List declared permissions and current states.").parses::<Self>()
    }
}

arguments! {
    pub struct PermissionsCommandSet {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        kind: String = Arg::option().help("Canonical permission kind."),
        status: String = Arg::option().help("Canonical target status."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandSet {
    pub fn command() -> Command {
        Command::new("set").about("Apply and confirm one application permission state.").parses::<Self>()
    }
}

arguments! {
    pub struct PermissionsCommandReset {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandReset {
    pub fn command() -> Command {
        Command::new("reset").about("Reset all application permissions to Ask.").parses::<Self>()
    }
}

fn permissions_description(result: &AppPermissionsResult) -> String {
    let human = result
        .permissions
        .iter()
        .map(|permission| {
            let settable: Vec<&str> = permission.settable_statuses.iter().map(PermissionStatus::as_str).collect();
            let suffix = permission.note.as_ref().map(|note| format!(" note={note}")).unwrap_or_default();
            format!(
                "{}\t{}\tsettable={}{suffix}",
                permission.kind.as_str(),
                permission.status.as_str(),
                settable.join(",")
            )
        })
        .collect::<Vec<_>>()
        .join("\n");
    if human.is_empty() { "No application permissions declared.".to_owned() } else { human }
}

fn unsupported_option(field: &str, value: &str) -> TrailClientError {
    let mut error =
        TrailClientError::new(TrailClientErrorCode::InvalidArgument, "The permission option is not supported.");
    error.details = vec![TrailErrorDetail::new("field", field), TrailErrorDetail::new("value", value)];
    error
}

#[async_trait]
impl TrailRun for PermissionsCommandList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.list_app_permissions(&selected, &self.app).await?;
            output.success("permissions list", &result, self.json, &permissions_description(&result))
        }
        .await;
        output.finish("permissions list", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for PermissionsCommandSet {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let kind = PermissionKind::from_raw(&self.kind).ok_or_else(|| unsupported_option("kind", &self.kind))?;
            let status =
                PermissionStatus::from_raw(&self.status).ok_or_else(|| unsupported_option("status", &self.status))?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.set_app_permission(&selected, &self.app, kind, status.into()).await?;
            output.success("permissions set", &result, self.json, &permissions_description(&result))
        }
        .await;
        output.finish("permissions set", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for PermissionsCommandReset {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.reset_app_permissions(&selected, &self.app).await?;
            output.success("permissions reset", &result, self.json, &permissions_description(&result))
        }
        .await;
        output.finish("permissions reset", self.json, outcome)
    }
}
