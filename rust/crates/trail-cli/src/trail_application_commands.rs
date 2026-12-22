use trail_args::{Arg, Parsing, arguments};

use crate::*;

pub struct ApplicationCommand;

impl ApplicationCommand {
    pub fn command() -> Command {
        Command::new("app")
            .about("Inspect and control applications through the Runtime Session.")
            .subcommand(ApplicationListCommand::command())
            .subcommand(ApplicationContextCommand::command())
            .subcommand(ApplicationSelectCommand::command())
            .subcommand(ApplicationInstallCommand::command())
            .subcommand(ApplicationUninstallCommand::command())
            .subcommand(ApplicationLaunchCommand::command())
            .subcommand(ApplicationActivateCommand::command())
            .subcommand(ApplicationTerminateCommand::command())
            .subcommand(ApplicationResetCommand::command())
            .subcommand(ApplicationClearDataCommand::command())
            .subcommand(ApplicationInfoCommand::command())
            .subcommand(ApplicationExportCommand::command())
            .subcommand(ApplicationOpenDataCommand::command())
            .subcommand(ApplicationOpenURLCommand::command())
            .subcommand(ApplicationLinksCommand::command())
            .subcommand(ApplicationIconCommand::command())
    }
}

arguments! {
    pub struct ApplicationDeviceOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct ApplicationListCommand {
        details: bool = Arg::flag().help("Also read each user app's details (one read per app; no data sizes)."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .parses::<Self>()
    }
}

arguments! {
    /// What is on screen: the focused application, every application on screen (more than one on a
    /// split screen) and the selected application's presence.
    pub struct ApplicationContextCommand {
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationContextCommand {
    pub fn command() -> Command {
        Command::new("context")
            .about("Show the focused application, every application on screen, and the selected one's presence.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationSelectCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationSelectCommand {
    pub fn command() -> Command {
        Command::new("select")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationInstallCommand {
        path: String = Arg::argument().help("Path to a local application artifact (.app or .ipa for iOS, .apk for Android)."),
        launch: bool = Arg::flag().help("Launch the installed application right after installing it."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationInstallCommand {
    pub fn command() -> Command {
        Command::new("install")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationUninstallCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        options: ApplicationDeviceOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl ApplicationUninstallCommand {
    pub fn command() -> Command {
        Command::new("uninstall")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLaunchCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        relaunch: bool = Arg::flag().help("Terminate the app before launching it."),
        arguments: Vec<String> = Arg::option().long("arg").parsing(Parsing::Unconditional).help("Argument passed to the app. Repeat as needed."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationLaunchCommand {
    pub fn command() -> Command {
        Command::new("launch")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationActivateCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationActivateCommand {
    pub fn command() -> Command {
        Command::new("activate")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationTerminateCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationTerminateCommand {
    pub fn command() -> Command {
        Command::new("terminate")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationResetCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl ApplicationResetCommand {
    pub fn command() -> Command {
        Command::new("reset")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationOpenURLCommand {
        value: String = Arg::argument().help("Absolute URL to open on the device."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationOpenURLCommand {
    pub fn command() -> Command {
        Command::new("open-url")
            .parses::<Self>()
    }
}

arguments! {
    /// The icon the device shows for an application.
    pub struct ApplicationIconCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        output: Option<String> = Arg::option().help("Write the icon image to this file."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationIconCommand {
    pub fn command() -> Command {
        Command::new("icon")
            .about("Read an application's icon; with --output, save the image.")
            .parses::<Self>()
    }
}

/// Deep links saved per application, shared by every device.
pub struct ApplicationLinksCommand;

impl ApplicationLinksCommand {
    pub fn command() -> Command {
        Command::new("links")
            .about("List, save, or delete the deep links saved for an application.")
            .subcommand(ApplicationLinksCommandList::command())
            .subcommand(ApplicationLinksCommandSave::command())
            .subcommand(ApplicationLinksCommandDelete::command())
    }
}

arguments! {
    pub struct ApplicationLinksCommandList {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandList {
    pub fn command() -> Command {
        Command::new("list")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLinksCommandSave {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        name: String = Arg::option().help("Link name."),
        url: String = Arg::option().help("Absolute URL, including its scheme."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandSave {
    pub fn command() -> Command {
        Command::new("save")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLinksCommandDelete {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        link_id: String = Arg::argument().help("Link ID, as listed."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandDelete {
    pub fn command() -> Command {
        Command::new("delete")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationClearDataCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationClearDataCommand {
    pub fn command() -> Command {
        Command::new("clear-data")
            .about("Quit the application and erase its data; it stays installed and closed.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationInfoCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        data_size: bool = Arg::flag().help("Also measure the application's data (walks every file)."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationInfoCommand {
    pub fn command() -> Command {
        Command::new("info")
            .about("Show an installed application's details: dates, technology, minimum OS, sizes.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationExportCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        destination: String = Arg::argument().help("Destination folder on this Mac; created when missing."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Copy the installed application to a folder on this Mac (.app on iOS, APKs on Android).")
            .parses::<Self>()
    }
}

arguments! {
    /// Opens the app's data folder in Finder, as the Desktop does. Only an iOS Simulator app keeps
    /// its data on this Mac.
    pub struct ApplicationOpenDataCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationOpenDataCommand {
    pub fn command() -> Command {
        Command::new("open-data")
            .about("Open the application's data folder in Finder (iOS Simulator).")
            .parses::<Self>()
    }
}

