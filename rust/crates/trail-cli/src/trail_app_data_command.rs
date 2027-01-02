use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client_models::{AppDataContentKind, AppDataContentResult, AppDataTableResult};

use crate::environment::CommandEnvironment;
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
        Command::new("sources").parses::<Self>()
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
        Command::new("read").parses::<Self>()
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
        Command::new("table").parses::<Self>()
    }
}

fn content_description(result: &AppDataContentResult) -> String {
    match result.kind {
        AppDataContentKind::KeyValue => result
            .groups
            .iter()
            .flat_map(|group| {
                group.entries.iter().map(move |entry| format!("{}\t{}\t{}", group.name, entry.key, entry.value))
            })
            .collect::<Vec<_>>()
            .join("\n"),
        AppDataContentKind::Tables => result
            .tables
            .iter()
            .map(|table| {
                format!(
                    "{}\trows{}{}\tinternal={}",
                    table.name,
                    if table.row_count_is_lower_bound == Some(true) { ">=" } else { "=" },
                    table.row_count,
                    table.is_internal
                )
            })
            .collect::<Vec<_>>()
            .join("\n"),
    }
}

fn table_description(result: &AppDataTableResult) -> String {
    std::iter::once(result.columns.join("\t"))
        .chain(result.rows.iter().map(|row| row.join("\t")))
        .collect::<Vec<_>>()
        .join("\n")
}

#[async_trait]
impl TrailRun for AppDataSourcesCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.list_app_data_sources(&selected, &self.app).await?;
            let human = if result.sources.is_empty() {
                "No App Data sources.".to_owned()
            } else {
                result
                    .sources
                    .iter()
                    .map(|source| format!("{}\t{}\t{}", source.kind.as_str(), source.source_id, source.name))
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            output.success("app-data.sources", &result, self.json, &human)
        }
        .await;
        output.finish("app-data.sources", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AppDataReadCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.read_app_data_content(&selected, &self.app, &self.source).await?;
            output.success("app-data.read", &result, self.json, &content_description(&result))
        }
        .await;
        output.finish("app-data.read", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AppDataTableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment
                .read_app_data_table(
                    &selected,
                    &self.app,
                    &self.source,
                    &self.table,
                    self.offset,
                    self.limit,
                    self.include_internal,
                )
                .await?;
            output.success("app-data.table", &result, self.json, &table_description(&result))
        }
        .await;
        output.finish("app-data.table", self.json, outcome)
    }
}
