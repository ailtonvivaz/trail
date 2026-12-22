use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    /// Redacted flow summaries and details from the daemon's traffic ring.
    pub struct NetworkFlowsCommand {
        operation: String = Arg::argument().help("list, detail, or schema.").default_value("list"),
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        flow: Option<String> = Arg::option().help("Flow identity, for detail and schema."),
        limit: i64 = Arg::option().help("Most recent flows to list, 1 through 100.").default_value("20"),
        host: Option<String> = Arg::option().help("List only flows whose URL host contains this text (case-insensitive substring)."),
        method: Option<String> = Arg::option().help("List only flows with this HTTP method (case-insensitive, exact)."),
        status: Option<String> = Arg::option().help("List only flows with this status: a code (404) or a class (4xx, 5xx). Flows without a response never match."),
        route: Option<String> = Arg::option().help("List only flows whose URL path contains this route text (case-sensitive substring)."),
        device: Option<String> = Arg::option().help("Device that owns the traffic. Optional: the traffic id identifies its device."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkFlowsCommand {
    pub fn command() -> Command {
        Command::new("flows")
            .about("List retained flows, read one flow, or report its body schemas.")
            .parses::<Self>()
    }
}

arguments! {
    /// The retained request or response body of one flow.
    pub struct NetworkBodyCommand {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        flow: String = Arg::option().help("Flow identity."),
        direction: String = Arg::option().help("request or response.").default_value("response"),
        output: Option<String> = Arg::option().help("Write the body to this file instead of printing it."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        raw: bool = Arg::flag().help("Keep the bytes as captured; by default gzip, deflate and br bodies are decoded."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkBodyCommand {
    pub fn command() -> Command {
        Command::new("body")
            .about("Read the retained request or response body of one flow.")
            .parses::<Self>()
    }
}

arguments! {
    /// A HAR 1.2 archive of the traffic, written to a file.
    pub struct NetworkHARCommand {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        output: String = Arg::option().help("Destination .har file."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkHARCommand {
    pub fn command() -> Command {
        Command::new("har")
            .about("Export the traffic as a HAR file.")
            .parses::<Self>()
    }
}

/// Bandwidth, latency, loss, or offline shaping applied to one traffic's traffic.
pub struct NetworkConditionCommand;

impl NetworkConditionCommand {
    pub fn command() -> Command {
        Command::new("condition")
            .about("Read, apply, clear, or reconcile the network condition of a traffic.")
            .subcommand(NetworkConditionCommandStatus::command())
            .subcommand(NetworkConditionCommandApply::command())
            .subcommand(NetworkConditionCommandClear::command())
            .subcommand(NetworkConditionCommandReconcile::command())
    }
}

arguments! {
    pub struct NetworkConditionCommandStatus {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandStatus {
    pub fn command() -> Command {
        Command::new("status")
            .about("Read the network condition of a traffic.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandApply {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        profile: String = Arg::option().help("unlimited, wifi, 4g, 3g, edge, offline, or custom."),
        down: i64 = Arg::option().help("With custom: downlink in kbps (0 is unlimited).").default_value("0"),
        up: i64 = Arg::option().help("With custom: uplink in kbps (0 is unlimited).").default_value("0"),
        latency: i64 = Arg::option().help("With custom: added latency in milliseconds.").default_value("0"),
        loss: f64 = Arg::option().help("With custom: packet loss from 0 through 1.").default_value("0.0"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandApply {
    pub fn command() -> Command {
        Command::new("apply")
            .about("Apply a preset profile or custom shaping to a traffic.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandClear {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandClear {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Remove the network condition of a traffic.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandReconcile {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandReconcile {
    pub fn command() -> Command {
        Command::new("reconcile")
            .about("Reapply the traffic's recorded network condition.")
            .parses::<Self>()
    }
}

