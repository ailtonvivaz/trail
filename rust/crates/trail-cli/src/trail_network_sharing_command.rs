use async_trait::async_trait;
use time::OffsetDateTime;
use trail_args::{Arg, arguments};
use trail_base::{THIS_HOST, this_host};
use trail_client_models::{
    TrailNetworkSharingChange, TrailNetworkSharingDevice, TrailNetworkSharingDeviceKind, TrailNetworkSharingIssue,
    TrailNetworkSharingStatus,
};

use crate::environment::CommandEnvironment;
use crate::*;

/// `trail network-sharing …`: the same state and changes as Trail Desktop's Settings › Network.
pub struct NetworkSharingCommand;

impl NetworkSharingCommand {
    pub fn command() -> Command {
        Command::new("network-sharing")
            .about(concat!(
                "Let physical devices on the same Wi-Fi open chosen domains through ",
                this_host!(),
                "'s network and VPN."
            ))
            .discussion(concat!(
                "Add a domain, turn it on, then add each device once per Wi-Fi network. Only the domains go through ",
                this_host!(),
                "; everything else on the device goes straight out. Trail relays encrypted traffic without opening it."
            ))
            .subcommand(NetworkSharingStatusCommand::command())
            .subcommand(NetworkSharingEnableCommand::command())
            .subcommand(NetworkSharingDisableCommand::command())
            .subcommand(NetworkSharingAddDomainCommand::command())
            .subcommand(NetworkSharingRemoveDomainCommand::command())
            .subcommand(NetworkSharingAddDeviceCommand::command())
            .subcommand(NetworkSharingRemoveDeviceCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct NetworkSharingStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about(concat!("Whether sharing is on, ", this_host!(), "'s address, the domains and the devices."))
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingEnableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingEnableCommand {
    pub fn command() -> Command {
        Command::new("enable")
            .about("Turn sharing on; it needs at least one domain and stays on after a restart.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingDisableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingDisableCommand {
    pub fn command() -> Command {
        Command::new("disable")
            .about("Turn sharing off and close the devices' connections; they stay in the list.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingAddDomainCommand {
        domain: String = Arg::argument().help("A host name, or a pattern where * is any characters: hml.example.com is that host only, '*.example.com' its subdomains, 'hml-*.example.com' the hosts that match. Quote a pattern."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingAddDomainCommand {
    pub fn command() -> Command {
        Command::new("add-domain")
            .about(concat!("Send a host, or the hosts a pattern with * matches, through ", this_host!(), "."))
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingRemoveDomainCommand {
        domain: String = Arg::argument().help("The domain, as `trail network-sharing status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingRemoveDomainCommand {
    pub fn command() -> Command {
        Command::new("remove-domain")
            .about(concat!(
                "Stop sending a domain through ",
                this_host!(),
                "; removing the last one turns sharing off."
            ))
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingAddDeviceCommand {
        json: bool = Arg::flag().help("Emit one stable JSON result envelope (it includes the one-time link)."),
    }
}

impl NetworkSharingAddDeviceCommand {
    pub fn command() -> Command {
        Command::new("add-device")
            .about("Show a QR code for the device's camera; it opens a page with the steps and works once, for 90 seconds.")
            .discussion("The link is a secret: open it only on the device you mean to add, on a Wi-Fi network you trust.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkSharingRemoveDeviceCommand {
        device: String = Arg::argument().help("Device ID, as `trail network-sharing status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkSharingRemoveDeviceCommand {
    pub fn command() -> Command {
        Command::new("remove-device")
            .about(concat!("Stop a device from using ", this_host!(), "'s network and close its connections."))
            .parses::<Self>()
    }
}

fn network_sharing_description(status: &TrailNetworkSharingStatus) -> String {
    let mut lines = vec![if !status.enabled {
        "Network sharing: off (turn it on with `trail network-sharing enable`)".to_owned()
    } else if status.listening {
        format!("Network sharing: on, at {} port {}", status.addresses.join(", "), status.port)
    } else if status.issue == Some(TrailNetworkSharingIssue::PortUnavailable) {
        format!("Network sharing: on, but Trail couldn't open port {}", status.port)
    } else {
        concat!("Network sharing: on, but ", this_host!(), " is not on a local network").to_owned()
    }];
    lines.push(if status.domains.is_empty() {
        "Domains: none (add one with `trail network-sharing add-domain <domain>`)".to_owned()
    } else {
        format!("Domains: {}", status.domains.join(", "))
    });
    if status.devices.is_empty() {
        lines.push("Devices: none (add one with `trail network-sharing add-device`)".to_owned());
        return lines.join("\n");
    }
    lines.push("Devices:".to_owned());
    for device in &status.devices {
        let name = device.name.as_deref().map_or_else(|| kind_name(device.kind).to_owned(), printable_remote_text);
        let address = device.ip_address.as_ref().map(|address| format!(", {address}")).unwrap_or_default();
        lines.push(format!("  {}  {name}{address}, {}", device.id, device_use(device)));
    }
    lines.join("\n")
}

fn device_use(device: &TrailNetworkSharingDevice) -> String {
    if device.address_changed {
        return concat!("set up with an address ", this_host!(), " no longer has, add it again").to_owned();
    }
    if device.in_use {
        return "in use".to_owned();
    }
    match device.last_used_at {
        Some(last_used) => format!("last used {}", internet_date_time_text(last_used)),
        None => concat!("its Wi-Fi settings do not use ", this_host!(), " yet").to_owned(),
    }
}

fn kind_name(kind: TrailNetworkSharingDeviceKind) -> &'static str {
    match kind {
        TrailNetworkSharingDeviceKind::Iphone => "iPhone",
        TrailNetworkSharingDeviceKind::Ipad => "iPad",
        TrailNetworkSharingDeviceKind::Android => "Android device",
        TrailNetworkSharingDeviceKind::Other => "Device",
    }
}

async fn change_sharing(
    change: TrailNetworkSharingChange,
    command: &str,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let status = environment.change_network_sharing(change).await?;
        output.success(command, &status, json, &network_sharing_description(&status))
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for NetworkSharingStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network-sharing status";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let status = environment.network_sharing().await?;
            output.success(COMMAND, &status, self.json, &network_sharing_description(&status))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkSharingAddDeviceCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network-sharing add-device";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let invitation = environment.start_network_sharing_invitation().await?;
            let seconds =
                (invitation.expires_at.0 - OffsetDateTime::now_utc()).as_seconds_f64().round().max(0.0) as i64;
            let mut lines = qr_lines(&invitation.url);
            lines.push(format!("Link: {}", invitation.url));
            lines.push(format!(
                "Scan it with the camera of the device, on the same Wi-Fi as {THIS_HOST}, and follow the page. Works once, for {seconds} s."
            ));
            output.success(COMMAND, &invitation, self.json, &lines.join("\n"))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkSharingEnableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_sharing(TrailNetworkSharingChange::Enabled(true), "network-sharing enable", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for NetworkSharingDisableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_sharing(TrailNetworkSharingChange::Enabled(false), "network-sharing disable", self.json, environment)
            .await
    }
}

#[async_trait]
impl TrailRun for NetworkSharingAddDomainCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_sharing(
            TrailNetworkSharingChange::AddDomain(self.domain.clone()),
            "network-sharing add-domain",
            self.json,
            environment,
        )
        .await
    }
}

#[async_trait]
impl TrailRun for NetworkSharingRemoveDomainCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_sharing(
            TrailNetworkSharingChange::RemoveDomain(self.domain.clone()),
            "network-sharing remove-domain",
            self.json,
            environment,
        )
        .await
    }
}

#[async_trait]
impl TrailRun for NetworkSharingRemoveDeviceCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_sharing(
            TrailNetworkSharingChange::RemoveDevice { id: self.device.clone() },
            "network-sharing remove-device",
            self.json,
            environment,
        )
        .await
    }
}
