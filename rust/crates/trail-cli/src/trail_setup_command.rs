use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum SetupPlatformArgument {
        Ios = "ios",
        Android = "android",
    }
}

/// `trail setup`: what each platform needs before it has a device (iOS: the Simulator runtime and a
/// simulator) and the daemon-owned job that gets it there. The same document and the same rules as
/// the Desktop's platform row and the MCP's `get_platform_setup`, `start_platform_setup` and `cancel_platform_setup` tools.
pub struct SetupCommand;

impl SetupCommand {
    pub fn command() -> Command {
        Command::new("setup")
            .about("See what each platform needs and set it up: download the iOS Simulator runtime and create a simulator.")
            .discussion("With no subcommand, prints one line per platform. `start` runs the platform's plan as a job owned by the Trail daemon: it keeps going if this command stops, if you close the Desktop or press ⌘Q; only quitting Trail completely stops it. Starting downloads gigabytes, so it needs --confirm; without it the command prints what it would do and stops. Starting while a job runs for that platform joins the job. Trail never installs or updates Xcode.")
            .subcommand(SetupStatusCommand::command())
            .subcommand(SetupStartCommand::command())
            .subcommand(SetupCancelCommand::command())
            .subcommand(SetupLicenseCommand::command())
            .subcommand(SetupCatalogCommand::command())
            .subcommand(SetupWatchCommand::command())
            .subcommand(SetupDetectCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct SetupStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Print what each platform needs, the plan size and the free disk space.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupDetectCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupDetectCommand {
    pub fn command() -> Command {
        Command::new("detect")
            .about("Check every platform again now (after installing Xcode, for example).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupCancelCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupCancelCommand {
    pub fn command() -> Command {
        Command::new("cancel")
            .about("Cancel the platform's running setup job.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupLicenseCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        id: String = Arg::argument().help("The license id `trail setup` lists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupLicenseCommand {
    pub fn command() -> Command {
        Command::new("license")
            .about("Print the text of a license a platform's setup needs accepted (see `trail setup`).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupCatalogCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupCatalogCommand {
    pub fn command() -> Command {
        Command::new("catalog")
            .about("List the models and systems a new device can be made from (installed, download size, what is unavailable).")
            .discussion("The ids it prints are what `trail setup start <platform> --model` takes; systems are picked with --build (iOS runtime build) or --api (Android API level). Starting with --model, --build/--api or --name adds one more device, even when the platform is ready. A system lists the models it runs (`modelIds` in --json); pick the system first, then one of its models.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupWatchCommand {
        once: bool = Arg::flag().help("Print the current state once and exit."),
        json: bool = Arg::flag().help("Emit one NDJSON object per message."),
    }
}

impl SetupWatchCommand {
    pub fn command() -> Command {
        Command::new("watch")
            .about("Follow the setup state of every platform until interrupted: the platformSetup topic, as trail observe.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupStartCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        build: Option<String> = Arg::option().help("Runtime build to install (default: the one matching the selected Xcode)."),
        model: Option<String> = Arg::option().help("Device type ID of the simulator to create (default: the newest iPhone Pro)."),
        accept_license: Vec<String> = Arg::option().help("License id to accept (repeatable); read it first with `trail setup license <platform> <id>`."),
        system_version: Option<String> = Arg::option().alias("api").help("System to set up: an Android API level (--api 36) or an iOS version from `trail setup catalog` (default: the platform's choice)."),
        name: Option<String> = Arg::option().help("Name of the device to create (default: the model's name)."),
        component: Vec<String> = Arg::option().help("Set up only this component (repeatable): `platform-tools` installs Android's adb without the emulator, system image or device."),
        detach: bool = Arg::flag().help("Return as soon as the job started instead of following it."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl SetupStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .about("Run the platform's setup plan (iOS: download the Simulator runtime, create a simulator).")
            .discussion("Needs --confirm: the plan downloads gigabytes. Without it the command prints the steps, the download size and the disk space it needs, and exits non-zero. Without --detach it follows the job until it ends and exits 0 only when it succeeded; Ctrl-C detaches, the job keeps running in the daemon (`trail setup cancel ios` stops it). --model picks the simulator's device type (a CoreSimulator device type ID); the default is the newest iPhone Pro the runtime supports. --build picks another runtime build. --model, --build or --api (the system, see `trail setup catalog`) and --name add one more device of that combination, even when the platform is ready; the system downloads first when it is not installed.")
            .parses::<Self>()
    }
}

