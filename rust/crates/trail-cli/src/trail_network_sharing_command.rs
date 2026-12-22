use trail_args::{Arg, arguments};

use crate::*;

/// `trail network-sharing …`: the same state and changes as Trail Desktop's Settings › Network.
pub struct NetworkSharingCommand;

impl NetworkSharingCommand {
    pub fn command() -> Command {
        Command::new("network-sharing")
            .about("Let physical devices on the same Wi-Fi open chosen domains through this Mac's network and VPN.")
            .discussion("Add a domain, turn it on, then add each device once per Wi-Fi network. Only the domains go through this Mac; everything else on the device goes straight out. Trail relays encrypted traffic without opening it.")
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
            .about("Whether sharing is on, this Mac's address, the domains and the devices.")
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
            .about("Send a host, or the hosts a pattern with * matches, through this Mac.")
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
            .about("Stop sending a domain through this Mac; removing the last one turns sharing off.")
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
            .about("Stop a device from using this Mac's network and close its connections.")
            .parses::<Self>()
    }
}

