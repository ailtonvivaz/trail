use async_trait::async_trait;
use time::OffsetDateTime;
use trail_args::{Arg, arguments};
use trail_base::this_host;
use trail_client::PhysicalDevicePairingQRCode;
use trail_client_models::{
    TrailRemoteAccessStatus, TrailRemoteNearbyPairingState, TrailRemotePairingKind, TrailRemotePairingSecretKind,
    is_control_scalar,
};

use crate::environment::{CommandEnvironment, RemoteAccessAction};
use crate::*;

/// `trail remote …`: remote access to this Mac, the same actions as the Desktop's
/// Settings and the MCP tool (`TrailRemoteAccessAction`).
pub struct RemoteCommand;

impl RemoteCommand {
    pub fn command() -> Command {
        Command::new("remote")
            .about(concat!("Let a paired iPhone or iPad use ", this_host!(), "'s devices over the local network."))
            .subcommand(RemoteStatusCommand::command())
            .subcommand(RemoteEnableCommand::command())
            .subcommand(RemoteDisableCommand::command())
            .subcommand(RemotePairCommand::command())
            .subcommand(RemoteResumeCommand::command())
            .subcommand(RemoteAllowCommand::command())
            .subcommand(RemoteRefuseCommand::command())
            .subcommand(RemoteRevokeCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct RemoteStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about(concat!(
                "Whether remote access is on, ",
                this_host!(),
                "'s addresses, paired devices and devices waiting."
            ))
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteEnableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteEnableCommand {
    pub fn command() -> Command {
        Command::new("enable")
            .about("Turn remote access on: a TLS listener on the local network, for paired devices only.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteDisableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteDisableCommand {
    pub fn command() -> Command {
        Command::new("disable").about("Turn remote access off and close every remote connection.").parses::<Self>()
    }
}

arguments! {
    pub struct RemotePairCommand {
        json: bool = Arg::flag().help("Emit one stable JSON result envelope (it includes the one-time pairing URL)."),
    }
}

impl RemotePairCommand {
    pub fn command() -> Command {
        Command::new("pair")
            .about("Show a pairing link and QR to scan with Trail on the iPhone or iPad; it works once, for two minutes.")
            .discussion("The link holds a secret: use it only on the device you mean to pair. The Mac still asks to allow the device: read the code it shows, then run `trail remote allow <request> --code <code>`.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteAllowCommand {
        request: String = Arg::argument().help("Request ID, as `trail remote status` prints it."),
        code: Option<String> = Arg::option().help("The six digits shown on the iPhone or iPad (a wrong code leaves it waiting)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteAllowCommand {
    pub fn command() -> Command {
        Command::new("allow")
            .about("Allow a device waiting to pair, with the six-digit code it shows.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteResumeCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteResumeCommand {
    pub fn command() -> Command {
        Command::new("resume")
            .about("Accept nearby pairing again after three refused or expired requests paused it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteRefuseCommand {
        request: String = Arg::argument().help("Request ID, as `trail remote status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteRefuseCommand {
    pub fn command() -> Command {
        Command::new("refuse").about("Refuse a device waiting to pair.").parses::<Self>()
    }
}

arguments! {
    pub struct RemoteRevokeCommand {
        client: String = Arg::argument().help("Client ID, as `trail remote status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteRevokeCommand {
    pub fn command() -> Command {
        Command::new("revoke")
            .about("Forget a paired device and close its connections; it must pair again.")
            .parses::<Self>()
    }
}

/// What the daemon sends, without control or format characters, so nothing a device chose for its
/// name can drive the terminal (the daemon already refuses such names at pairing).
pub(crate) fn printable_remote_text(text: &str) -> String {
    text.chars()
        .filter(|&character| !is_control_scalar(character) && !matches!(character, '\u{2028}' | '\u{2029}'))
        .take(128)
        .collect()
}

/// `ab12cd34...` in groups of four, so a person can compare it with the device.
fn grouped(fingerprint: &str) -> String {
    let characters: Vec<char> = fingerprint.chars().collect();
    characters.chunks(4).map(|group| group.iter().collect::<String>()).collect::<Vec<_>>().join(" ")
}

/// The QR in half blocks: two modules per character row, with the quiet zone.
pub(crate) fn qr_lines(text: &str) -> Vec<String> {
    let Ok(code) = PhysicalDevicePairingQRCode::new(text) else {
        return vec![format!("Pairing URL: {text}")];
    };
    // One module of border around the code and two of quiet zone.
    let margin = 3;
    let span = code.modules.len() + margin * 2;
    let dark = |row: usize, column: usize| {
        let (Some(row), Some(column)) = (row.checked_sub(margin), column.checked_sub(margin)) else {
            return false;
        };
        code.modules.get(row).and_then(|line| line.get(column)).copied().unwrap_or(false)
    };
    (0..span)
        .step_by(2)
        .map(|row| {
            (0..span)
                // Light text on a dark terminal: a dark module is a space.
                .map(|column| match (dark(row, column), dark(row + 1, column)) {
                    (false, false) => '\u{2588}',
                    (false, true) => '\u{2580}',
                    (true, false) => '\u{2584}',
                    (true, true) => ' ',
                })
                .collect()
        })
        .collect()
}

fn nearby_line(state: &TrailRemoteNearbyPairingState, now: OffsetDateTime) -> String {
    if let Some(until) = state.paused_until
        && until.0 > now
    {
        let seconds = (until.0 - now).as_seconds_f64().ceil() as i64;
        return format!(
            "Nearby pairing: paused for {seconds} s after refused requests (`trail remote resume` lifts it)"
        );
    }
    if state.accepting {
        return "Nearby pairing: accepting".to_owned();
    }
    if state.approver_present {
        "Nearby pairing: not accepting".to_owned()
    } else {
        concat!("Nearby pairing: not accepting (open Trail on ", this_host!(), " to approve)").to_owned()
    }
}

fn origin_text(origin: Option<&str>) -> String {
    origin.map(|origin| format!(", from {}", printable_remote_text(origin))).unwrap_or_default()
}

fn remote_access_description(status: &TrailRemoteAccessStatus, now: OffsetDateTime) -> String {
    let mut lines = Vec::new();
    if status.enabled {
        let state = if status.listening { "on" } else { "on, but the listener is not running" };
        lines.push(format!("Remote access: {state}, port {}", status.port));
        if !status.addresses.is_empty() {
            lines.push(format!("Addresses: {}", status.addresses.join(", ")));
        }
        if status.local_network_denied {
            lines.push(
                concat!(
                    "Local Network: denied by macOS, so Trail for iPhone and iPad cannot find ",
                    this_host!(),
                    ". Allow Trail in System Settings \u{203A} Privacy & Security \u{203A} Local Network."
                )
                .to_owned(),
            );
        }
    } else {
        lines.push("Remote access: off (turn it on with `trail remote enable`)".to_owned());
    }
    lines.push(format!("Fingerprint: {}", grouped(&status.fingerprint)));

    if let Some(session) = &status.pairing_session {
        let seconds = (session.expires_at.0 - now).as_seconds_f64().round().max(0.0) as i64;
        lines.push(String::new());
        lines.extend(qr_lines(&session.pairing_url));
        lines.push(format!("Pairing link: {}", session.pairing_url));
        lines.push(format!(
            "Scan the QR or open the link in Trail on the iPhone or iPad. It holds a secret: use it only on that device, never share or log it. Works once, for {seconds} s."
        ));
        lines.push("Then allow the device with `trail remote allow <request> --code <code>`.".to_owned());
    }

    if !status.pending_requests.is_empty() {
        lines.push(String::new());
        lines.push("Waiting to pair:".to_owned());
        for request in &status.pending_requests {
            let progress = match request.nearby_progress() {
                Some(stage) => stage.to_owned(),
                None => format!("code {}", printable_remote_text(&request.confirmation_code)),
            };
            lines.push(format!(
                "  {}  {} ({})  {}{}  {progress}",
                printable_remote_text(&request.request_id),
                printable_remote_text(&request.device_name),
                printable_remote_text(&request.device_model),
                request.kind.as_str(),
                origin_text(request.origin.as_deref()),
            ));
        }
        if status.pending_requests.iter().any(|request| request.kind == TrailRemotePairingKind::Link) {
            lines.push(
                "Allow a link request with `trail remote allow <request> --code <code>`, typing the code the device shows.".to_owned(),
            );
        }
    }

    if !status.recent_direct_pairings.is_empty() {
        lines.push(String::new());
        lines.push("Paired by QR in the last minutes:".to_owned());
        for pairing in &status.recent_direct_pairings {
            lines.push(format!(
                "  {}  {} ({}){}, {}",
                printable_remote_text(&pairing.client_id),
                printable_remote_text(&pairing.device_name),
                printable_remote_text(&pairing.device_model),
                origin_text(pairing.origin.as_deref()),
                internet_date_time_text(pairing.paired_at)
            ));
        }
        lines.push("Not you? Forget it with `trail remote revoke <client>`.".to_owned());
    }

    if status.enabled {
        lines.push(String::new());
        lines.push(nearby_line(&status.nearby_pairing, now));
    }

    lines.push(String::new());
    if status.clients.is_empty() {
        lines.push("Paired devices: none".to_owned());
    } else {
        lines.push("Paired devices:".to_owned());
        for client in &status.clients {
            let mut facts = client.last_seen_at.map_or_else(
                || "never connected".to_owned(),
                |seen| format!("last seen {}", internet_date_time_text(seen)),
            );
            // A device in use renews its certificate long before this date; one past it pairs again.
            if let Some(expires) = client.certificate_expires_at {
                let date = internet_date_time_text(expires);
                facts += &if expires.0 > now {
                    format!(", certificate until {date}")
                } else {
                    format!(", certificate expired {date}, must pair again")
                };
            }
            lines.push(format!(
                "  {}  {} ({})  {facts}",
                printable_remote_text(&client.client_id),
                printable_remote_text(&client.device_name),
                printable_remote_text(&client.device_model)
            ));
        }
    }
    lines.join("\n")
}

async fn run_remote_access(
    action: RemoteAccessAction,
    command: &str,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let opening_link = matches!(action, RemoteAccessAction::Pair);
    let outcome: Operation = async {
        let mut status = environment.remote_access(action).await?;
        status.pairing_session =
            status.pairing_session.filter(|session| opening_link && session.kind == TrailRemotePairingSecretKind::Link);
        for request in &mut status.pending_requests {
            if request.kind != TrailRemotePairingKind::Link {
                request.confirmation_code.clear();
            }
        }
        let human = remote_access_description(&status, OffsetDateTime::now_utc());
        output.success(command, &status, json, &human)
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for RemoteAllowCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        // The daemon accepts this code only for a link request.
        let code = self
            .code
            .clone()
            .filter(|code| code.len() == 6 && code.bytes().all(|byte| byte.is_ascii_digit()))
            .ok_or_else(|| {
            CommandFailure::Usage(
                "Allowing a device needs --code <6 digits>: the code shown on the iPhone or iPad that is asking."
                    .to_owned(),
            )
        })?;
        let action = RemoteAccessAction::Allow { request_id: self.request.clone(), code: Some(code) };
        run_remote_access(action, "remote allow", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemoteStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(RemoteAccessAction::Status, "remote status", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemoteEnableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(RemoteAccessAction::Enable, "remote enable", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemoteDisableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(RemoteAccessAction::Disable, "remote disable", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemotePairCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(RemoteAccessAction::Pair, "remote pair", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemoteResumeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(RemoteAccessAction::ResumeNearby, "remote resume", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RemoteRefuseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(
            RemoteAccessAction::Refuse { request_id: self.request.clone() },
            "remote refuse",
            self.json,
            environment,
        )
        .await
    }
}

#[async_trait]
impl TrailRun for RemoteRevokeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_remote_access(
            RemoteAccessAction::Revoke { client_id: self.client.clone() },
            "remote revoke",
            self.json,
            environment,
        )
        .await
    }
}
