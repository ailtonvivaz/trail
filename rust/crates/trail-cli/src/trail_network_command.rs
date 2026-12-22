use trail_args::{Arg, arguments};

use crate::*;

pub struct NetworkCommand;

impl NetworkCommand {
    pub fn command() -> Command {
        Command::new("network")
            .about("Configure and inspect Network hooks for an application.")
            .subcommand(NetworkConfigureCommand::command())
            .subcommand(NetworkClearCommand::command())
            .subcommand(NetworkProbeCommand::command())
            .subcommand(NetworkEventsCommand::command())
            .subcommand(NetworkTrafficCommand::command())
            .subcommand(NetworkFlowsCommand::command())
            .subcommand(NetworkBodyCommand::command())
            .subcommand(NetworkHARCommand::command())
            .subcommand(NetworkConditionCommand::command())
    }
}

pub struct NetworkTrafficCommand;

impl NetworkTrafficCommand {
    pub fn command() -> Command {
        Command::new("traffic")
            .about("Manage the long-lived Network traffic lifecycle.")
            .subcommand(NetworkTrafficStartCommand::command())
            .subcommand(NetworkTrafficStatusCommand::command())
            .subcommand(NetworkTrafficStopCommand::command())
    }
}

arguments! {
    pub struct NetworkTrafficStartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help("Application bundle identifier whose traffic is captured."),
        traffic: Option<String> = Arg::option().help("Optional stable traffic identity. Generated when omitted."),
        relaunch: bool = Arg::flag().help("Relaunch the app when the traffic needs it to attach, then wait until it intercepts."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .about("Start or reattach Network traffic for one application.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkTrafficStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Read the live Network traffic state for one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkTrafficStopCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStopCommand {
    pub fn command() -> Command {
        Command::new("stop")
            .about("Stop Network traffic and release its device Session.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkEventsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        traffic: String = Arg::option().help("Traffic identity whose events are followed."),
        json: bool = Arg::flag().help("Emit event envelopes as NDJSON."),
    }
}

impl NetworkEventsCommand {
    pub fn command() -> Command {
        Command::new("events")
            .about("Follow Network events for one configured traffic: the retained ones first, then live.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConfigureCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        host: String = Arg::option().help("Proxy host visible from the application.").default_value("127.0.0.1"),
        port: i64 = Arg::option().help("Proxy TCP port."),
        ca_cert: Option<String> = Arg::option().help("Optional CA certificate path to install."),
        traffic: String = Arg::option().help("Traffic identity used to correlate hook events."),
        app: String = Arg::option().help("Application bundle identifier allowed to load the hook."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConfigureCommand {
    pub fn command() -> Command {
        Command::new("configure")
            .about("Configure proxy injection for an application on one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkClearCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkClearCommand {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Disable Network proxy injection on one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkProbeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        traffic: String = Arg::option().help("Expected traffic identity."),
        app: String = Arg::option().help("Expected application bundle identifier."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkProbeCommand {
    pub fn command() -> Command {
        Command::new("probe")
            .about("Verify that Network hooks are active in an application process.")
            .parses::<Self>()
    }
}

