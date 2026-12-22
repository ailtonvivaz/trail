use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::json;
use trail_api as api;
use trail_args::{Arg, Parent, arg_enum, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{LogArchiveExport, LogBackfillContract, LogBackfillResult, LogEntry, LogFollowEvent};

use crate::environment::CommandEnvironment;
use crate::trail_command_output::line;
use crate::*;

arg_enum! {
    pub enum LogSourceArgument {
        System = "system",
        Js = "js",
        Javascript = "javascript",
    }
}

arguments! {
    pub struct LogsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle identifier whose logs are read."),
        limit: i64 = Arg::option().help("Maximum number of log entries to return.").default_value("200"),
        seconds: i64 = Arg::option().help("Look back this many seconds.").default_value("30"),
        json: bool = Arg::flag().help(help::JSON),
        follow: bool = Arg::flag().help("Follow new log entries until interrupted."),
        source: Option<LogSourceArgument> = Arg::option().help("Only this source: system (the platform log) or js (a React Native app's console; needs --app)."),
    }
}

impl LogsCommand {
    pub fn command() -> Command {
        Command::new("logs")
            .about("Read or follow logs from one device or application.")
            .subcommand(LogsExportCommand::command())
            .parses::<Self>()
    }
}

arguments! {
    /// `trail logs export`: the device's own log archive (physical iPhone only), the explicit and slow companion of
    /// `trail logs`, which only reports what Trail has already seen of a physical iPhone's log.
    pub struct LogsExportCommand {
        // `--device` and `--json` belong to `trail logs`, which takes them wherever they appear.
        logs: Parent<LogsCommand>,
        archive: String = Arg::option().help("Folder to write the .logarchive into; created when it does not exist."),
        lookback: Option<i64> = Arg::option().help("Reach back this many seconds; default: everything the device keeps."),
    }
}

impl LogsExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Write the device's log archive (.logarchive) to a folder (physical iPhone only).")
            .discussion("The device builds the archive itself: it takes tens of seconds and can produce hundreds of MB. Open the result with Console.app or `log show --archive`. Any other device answers physical_unsupported.")
            .parses::<Self>()
    }
}

impl LogSourceArgument {
    fn log_source(self) -> api::LogSource {
        match self {
            LogSourceArgument::System => api::LogSource::System,
            LogSourceArgument::Js | LogSourceArgument::Javascript => api::LogSource::Javascript,
        }
    }
}

fn refused(message: &str, details: Vec<TrailErrorDetail>) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    error.details = details;
    error
}

fn validate_backfill(limit: i64, seconds: i64) -> TrailClientResult<()> {
    let bounds = [
        (limit, LogBackfillContract::MAXIMUM_LIMIT, "limit", "Log backfill limit must be within the supported range."),
        (
            seconds,
            LogBackfillContract::MAXIMUM_LOOKBACK_SECONDS,
            "lookbackSeconds",
            "Log backfill lookback must be within the supported range.",
        ),
    ];
    for (value, maximum, field, message) in bounds {
        if !(1..=maximum).contains(&value) {
            return Err(refused(
                message,
                vec![
                    TrailErrorDetail::new("field", field),
                    TrailErrorDetail::new("minimum", "1"),
                    TrailErrorDetail::new("maximum", maximum.to_string()),
                ],
            ));
        }
    }
    Ok(())
}

pub(crate) fn log_entry_description(entry: &LogEntry) -> String {
    let quoted = |value: &str| format!("\"{}\"", terminal_safe_log_text(value, false));
    let value = |value: &Option<String>| value.as_deref().map_or_else(|| "-".to_owned(), quoted);
    let number = |value: Option<i64>| value.map_or_else(|| "-".to_owned(), |value| value.to_string());
    let frame = entry
        .javascript
        .as_ref()
        .and_then(|detail| detail.stack.iter().find(|frame| !frame.is_internal).or_else(|| detail.stack.first()));
    let origin = frame
        .map(|frame| {
            let parts: Vec<String> = [
                frame.url.clone(),
                frame.line.map(|line| line.to_string()),
                frame.column.map(|column| column.to_string()),
            ]
            .into_iter()
            .flatten()
            .collect();
            format!(" at={}", quoted(&parts.join(":")))
        })
        .unwrap_or_default();
    format!(
        "timestamp={} level={} severity={} source={}{origin} process={} pid={} thread={} subsystem={} category={} tag={} message={} raw={}",
        value(&entry.source_timestamp),
        value(&entry.source_level),
        entry.severity.as_str(),
        entry.source.as_str(),
        value(&entry.process),
        number(entry.process_id),
        number(entry.thread_id),
        value(&entry.subsystem),
        value(&entry.category),
        value(&entry.tag),
        quoted(&entry.message),
        quoted(&entry.raw),
    )
}

fn log_backfill_description(result: &LogBackfillResult) -> String {
    let mut lines: Vec<String> = if result.entries.is_empty() {
        vec!["No log entries.".to_owned()]
    } else {
        result.entries.iter().map(log_entry_description).collect()
    };
    // A physical iPhone's backfill is what Trail has seen: say from when, so an empty or short
    // answer is not read as "nothing happened".
    if let Some(start) = result.coverage_start {
        lines.push(format!("coverage_start={}", timestamp_with_milliseconds(start)));
    }
    lines.join("\n")
}

fn log_archive_export_description(export: &LogArchiveExport) -> String {
    let megabytes = export.bytes as f64 / 1_048_576.0;
    let seconds = export.duration_milliseconds as f64 / 1_000.0;
    format!("{}\n  {megabytes:.1} MB in {seconds:.1} s", export.path)
}

async fn follow_logs(
    device_id: &str,
    scope: api::LogBackfillScope,
    application_id: Option<&str>,
    source: Option<api::LogSource>,
    json: bool,
    environment: &dyn CommandEnvironment,
    output: &TrailCommandOutput<'_>,
) -> Operation {
    let mut follow = environment.follow_logs(device_id, scope, application_id, source).await?;
    let events = &mut follow.events;
    let closer = &follow.closer;
    let outcome: Operation = async {
        let consume = async {
            let mut saw_terminal = false;
            while let Some(event) = events.next().await {
                match event? {
                    LogFollowEvent::Entry { entry, .. } => {
                        let text = if json {
                            line(&json!({"type": "logs.entry", "payload": encoded(&entry)?}))
                        } else {
                            format!("{}\n", log_entry_description(&entry))
                        };
                        environment.write_stream_output(&text)?;
                    }
                    LogFollowEvent::Dropped { sequence, count, reason } => {
                        if json {
                            environment.write_stream_output(&line(&json!({
                                "type": "logs.dropped",
                                "payload": {"sequence": sequence, "count": count, "reason": reason.as_str()},
                            })))?;
                        } else {
                            environment.write_standard_error(&format!(
                                "warning: dropped {count} log event(s): {}\n",
                                reason.as_str()
                            ));
                        }
                    }
                    LogFollowEvent::Closed { sequence, reason } => {
                        saw_terminal = true;
                        if json {
                            environment.write_stream_output(&line(&json!({
                                "type": "logs.closed",
                                "payload": {"sequence": sequence, "reason": reason},
                            })))?;
                        }
                    }
                }
            }
            if saw_terminal {
                return Ok(());
            }
            let mut error = TrailClientError::new(
                TrailClientErrorCode::DaemonUnavailable,
                "The log follow ended without a terminal event.",
            );
            error.retryable = true;
            Err(CommandError::from(error))
        };
        tokio::pin!(consume);
        tokio::select! {
            biased;
            finished = &mut consume => return finished,
            () = environment.wait_for_interrupt() => {}
        }
        // The events keep being read while the follow is closed.
        let close = async { closer.close().await.map_err(CommandError::from) };
        tokio::pin!(close);
        tokio::select! {
            biased;
            closed = &mut close => closed,
            finished = &mut consume => {
                finished?;
                close.await
            }
        }
    }
    .await;
    if outcome.is_err()
        && let Err(error) = closer.close().await
    {
        output.cleanup_failure(&error, "Log follow close");
    }
    outcome
}

#[async_trait]
impl TrailRun for LogsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let (scope, application_id) = match self.app.as_deref() {
                Some(app) => (api::LogBackfillScope::Application, Some(app)),
                None => (api::LogBackfillScope::Device, None),
            };
            if !self.follow {
                validate_backfill(self.limit, self.seconds)?;
            } else if self.limit != 200 || self.seconds != 30 {
                return Err(refused(
                    "Log backfill bounds cannot be combined with --follow.",
                    vec![TrailErrorDetail::new("field", "limit_or_seconds")],
                )
                .into());
            }
            let selected = select_device(self.device.as_deref(), environment)?;
            let source = self.source.map(LogSourceArgument::log_source);
            if self.follow {
                return follow_logs(&selected, scope, application_id, source, self.json, environment, &output).await;
            }
            let result = environment
                .read_log_backfill(&selected, scope, application_id, self.limit, self.seconds, source)
                .await?;
            output.diagnostics(&result.diagnostics);
            output.success("logs", &result, self.json, &log_backfill_description(&result))
        }
        .await;
        output.finish("logs", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LogsExportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let Parent(logs) = &self.logs;
        let (device, json) = (logs.device.as_deref(), logs.json);
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            if self.archive.is_empty() {
                return Err(refused(
                    "--archive must not be empty.",
                    vec![TrailErrorDetail::new("field", "destinationDirectory")],
                )
                .into());
            }
            if self.lookback.is_some_and(|lookback| lookback < 1) {
                return Err(refused(
                    "--lookback must be at least one second.",
                    vec![TrailErrorDetail::new("field", "lookbackSeconds")],
                )
                .into());
            }
            let selected = select_device(device, environment)?;
            let destination = standardized_path(&self.archive, &environment.current_directory());
            let result =
                environment.export_log_archive(&selected, self.lookback, &destination.display().to_string()).await?;
            output.success("logs.export", &result, json, &log_archive_export_description(&result))
        }
        .await;
        output.finish("logs.export", json, outcome)
    }
}
