use std::time::Duration;

use async_trait::async_trait;
use time::OffsetDateTime;
use trail_api as api;
use trail_args::{Arg, arguments};
use trail_client_models::{
    CrashDeletion, CrashDiscovery, CrashFrame, CrashListQuery, CrashProcessRole, CrashReadResult, CrashSummary,
};

use crate::environment::CommandEnvironment;
use crate::*;

/// `trail crash`: the crash collection the daemon keeps, the same one the desktop
/// shows. Every value is what the evidence said; nothing is guessed.
pub struct CrashCommand;

impl CrashCommand {
    pub fn command() -> Command {
        Command::new("crash")
            .about("List, show, export or clear the crashes Trail saw (and found in the system's reports).")
            .discussion("A crash is recorded the moment the process dies (provisional) and completes when the system's crash report arrives (seconds later). An action or wait that meets a crash fails with application_crashed and carries the crash id; `trail crash show <id> --wait 20` waits for the full report.")
            .subcommand(CrashListCommand::command())
            .subcommand(CrashShowCommand::command())
            .subcommand(CrashExportCommand::command())
            .subcommand(CrashClearCommand::command())
    }
}

arguments! {
    pub struct CrashListCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Only this app's crashes (bundle id / package)."),
        since: Option<String> = Arg::option().help("Only crashes since: a duration (30s, 10m, 2h, 1d) or an ISO 8601 instant."),
        all: bool = Arg::flag().help("System processes too."),
        limit: Option<i64> = Arg::option().help("At most this many (1–1000, default 50)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .about("The crashes in the collection, newest first: the user's apps unless --all.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashShowCommand {
        crash: String = Arg::argument().help("A crash id, or a unique start of one."),
        full: bool = Arg::flag().help("The whole crashed thread, exception and JavaScript frames, and the sources."),
        wait: Option<i64> = Arg::option().help("Wait up to this many seconds (≤ 30) for a provisional crash's system report."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashShowCommand {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show one crash: message, exception, stack trace and the raw sources it was built from.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashExportCommand {
        crash: String = Arg::argument().help("A crash id, or a unique start of one."),
        output: String = Arg::option().help("The folder to write the export into."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Copy a crash's crash.json and its raw system reports into a new folder.")
            .discussion("The folder is named after the crash and created inside --output; an existing export is never overwritten.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashClearCommand {
        crash_i_ds: Vec<String> = Arg::argument().help("Crash ids (or unique starts); none means every crash matching the filters."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Only this app's crashes (bundle id / package)."),
        all: bool = Arg::flag().help("System processes too."),
        yes: bool = Arg::flag().help("Confirm the deletion."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashClearCommand {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Delete crashes from the collection: the given ids, or every crash matching the filters.")
            .discussion("Without ids, every crash of the user's apps (narrowed by --device and --app) is deleted; --all includes system processes. The system keeps its own reports; Trail remembers them so they never come back.")
            .parses::<Self>()
    }
}

/// One block per crash: id, kind, completeness, when, app, then its headline.
pub(crate) fn crash_summary_text(crash: &CrashSummary) -> String {
    let mut first = format!("{}  {}  {}", crash.id, crash.kind.as_str(), crash.completeness.as_str());
    if let Some(reason) = crash.pending_reason {
        first += &format!(" ({})", reason.as_str());
    }
    first += &format!("  {}", timestamp_with_milliseconds(crash.occurred_at));
    let mut process = format!("  {}", crash.application_id.as_deref().unwrap_or(&crash.process_name));
    if let Some(pid) = crash.process_id {
        process += &format!("  pid {pid}");
    }
    if crash.process_role == CrashProcessRole::System {
        process += "  system";
    }
    if crash.discovery == CrashDiscovery::History {
        process += "  history";
    }
    let headline = crash.headline();
    let headline = headline.as_deref().unwrap_or("No message or exception was recorded.");
    format!("{first}\n{process}\n  {headline}")
}

/// The frames as the report wrote them.
fn crash_frame_lines(frames: &[CrashFrame]) -> Vec<String> {
    frames
        .iter()
        .map(|frame| {
            let symbol = frame.symbol.as_deref().or(frame.raw.as_deref()).unwrap_or("?");
            let mut line = format!("  #{}  {symbol}", frame.index);
            if let Some(image) = &frame.image {
                line += &format!("  {image}");
            }
            if let Some(location) = frame.source_location() {
                line += &format!("  ({location})");
            }
            line
        })
        .collect()
}

pub(crate) fn crash_read_text(result: &CrashReadResult) -> String {
    let mut lines = vec![crash_summary_text(&result.summary)];
    if let Some(exception) = &result.summary.exception {
        let parts: Vec<&str> = [&exception.kind, &exception.signal, &exception.subtype, &exception.termination]
            .into_iter()
            .filter_map(Option::as_deref)
            .collect();
        if !parts.is_empty() {
            lines.push(format!("  exception: {}", parts.join("  ")));
        }
    }
    if let Some(report) = &result.report {
        if let Some(thread) = &report.crashed_thread {
            let mut header = "stack trace".to_owned();
            if let Some(index) = thread.index {
                header += &format!(" · thread {index}");
            }
            if let Some(name) = thread.name.as_ref().or(thread.queue.as_ref()) {
                header += &format!(" · {name}");
            }
            lines.push(header);
            lines.extend(crash_frame_lines(&thread.frames));
        }
        if let Some(frames) = report.exception_frames.as_deref().filter(|frames| !frames.is_empty()) {
            lines.push("exception backtrace".to_owned());
            lines.extend(crash_frame_lines(frames));
        }
        if let Some(frames) = report.javascript_frames.as_deref().filter(|frames| !frames.is_empty()) {
            lines.push("JavaScript stack trace".to_owned());
            lines.extend(frames.iter().map(|frame| {
                let mut text = format!("  {}", frame.function_name.as_deref().unwrap_or("?"));
                if let Some(url) = &frame.url {
                    text += &format!("  {url}");
                }
                if let Some(number) = frame.line {
                    text += &format!(":{number}");
                }
                text
            }));
        }
        lines.push(format!("sources  ({})", result.path));
        lines.extend(report.sources.iter().map(|source| {
            let origin = source.file.as_deref().or(source.reference.as_deref()).unwrap_or("");
            format!("  {}  {origin}", source.kind.as_str())
        }));
    } else if !result.summary.frames.is_empty() {
        lines.push("stack trace (summary; --full for all)".to_owned());
        lines.extend(crash_frame_lines(&result.summary.frames));
    }
    lines.join("\n")
}

#[async_trait]
impl TrailRun for CrashListCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let since = self
                .since
                .as_deref()
                .map(|text| CrashListQuery::since_parsing(text, OffsetDateTime::now_utc()))
                .transpose()?;
            let query = CrashListQuery {
                device_id: self.device.clone(),
                application_id: self.app.clone(),
                since,
                include_system: self.all,
                limit: self.limit,
            };
            let result = environment.list_crashes(query).await?;
            let human = if result.crashes.is_empty() {
                "No crashes.".to_owned()
            } else {
                result.crashes.iter().map(crash_summary_text).collect::<Vec<_>>().join("\n\n")
            };
            output.success("crash.list", &result, self.json, &human)
        }
        .await;
        output.finish("crash.list", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CrashShowCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let detail = if self.full { api::CrashDetail::Full } else { api::CrashDetail::Summary };
            let result = match self.wait.filter(|wait| *wait > 0) {
                Some(wait) => {
                    let wait = Duration::from_secs(u64::try_from(wait).unwrap_or_default());
                    with_progress(
                        environment,
                        self.json,
                        "Waiting for the crash report…",
                        environment.read_crash(&self.crash, detail, Some(wait)),
                    )
                    .await?
                }
                None => environment.read_crash(&self.crash, detail, None).await?,
            };
            output.success("crash.show", &result, self.json, &crash_read_text(&result))
        }
        .await;
        output.finish("crash.show", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CrashExportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let directory = standardized_path(&self.output, &environment.current_directory());
            let result = environment.export_crash(&self.crash, &directory.display().to_string()).await?;
            let mut lines = vec![result.path.clone()];
            lines.extend(result.files.iter().map(|file| format!("  {file}")));
            output.success("crash.export", &result, self.json, &lines.join("\n"))
        }
        .await;
        output.finish("crash.export", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CrashClearCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if !self.yes {
            return Err(CommandFailure::Usage("Deleting crashes needs --yes.".to_owned()));
        }
        if !self.crash_i_ds.is_empty() && (self.device.is_some() || self.app.is_some() || self.all) {
            return Err(CommandFailure::Usage(
                "Give crash ids or filters (--device, --app, --all), not both.".to_owned(),
            ));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let deletion = if self.crash_i_ds.is_empty() {
                CrashDeletion::Matching {
                    device_id: self.device.clone(),
                    application_id: self.app.clone(),
                    include_system: self.all,
                }
            } else {
                CrashDeletion::Ids(self.crash_i_ds.clone())
            };
            let result = environment.delete_crashes(deletion).await?;
            let count = result.deleted.len();
            let human = if count == 0 {
                "Nothing deleted.".to_owned()
            } else {
                format!("Deleted {count} crash{}.", if count == 1 { "" } else { "es" })
            };
            output.success("crash.clear", &result, self.json, &human)
        }
        .await;
        output.finish("crash.clear", self.json, outcome)
    }
}
