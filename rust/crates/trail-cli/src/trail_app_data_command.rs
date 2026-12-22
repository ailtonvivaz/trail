use trail_args::{Arg, arguments};

use crate::*;

pub struct AppDataCommand;

impl AppDataCommand {
    pub fn command() -> Command {
        Command::new("app-data")
            .about("Inspect bounded, read-only application data.")
            .subcommand(AppDataSourcesCommand::command())
            .subcommand(AppDataReadCommand::command())
            .subcommand(AppDataTableCommand::command())
    }
}

arguments! {
    pub struct AppDataSourcesCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AppDataSourcesCommand {
    pub fn command() -> Command {
        Command::new("sources")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AppDataReadCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        source: String = Arg::option().help("Source ID returned by app-data sources."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AppDataReadCommand {
    pub fn command() -> Command {
        Command::new("read")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AppDataTableCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        source: String = Arg::option().help("SQLite source ID returned by app-data sources."),
        table: String = Arg::option().help("Exact SQLite table name."),
        offset: i64 = Arg::option().help("Zero-based row offset.").default_value("0"),
        limit: i64 = Arg::option().help("Rows to return (1...500).").default_value("100"),
        include_internal: bool = Arg::flag().help("Allow reading SQLite internal tables."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AppDataTableCommand {
    pub fn command() -> Command {
        Command::new("table")
            .parses::<Self>()
    }
}

