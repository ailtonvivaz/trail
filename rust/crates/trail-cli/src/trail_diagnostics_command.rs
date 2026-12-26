use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::this_host;
use trail_support_export::{DiagnosticsExport, DiagnosticsSectionStatus};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct DiagnosticsCommand;

impl DiagnosticsCommand {
    pub fn command() -> Command {
        Command::new("diagnostics")
            .about(concat!("Package what is needed to understand a problem with Trail on ", this_host!(), "."))
            .subcommand(DiagnosticsExportCommand::command())
    }
}

arguments! {
    pub struct DiagnosticsExportCommand {
        output: Option<String> = Arg::option().help("A .zip file to write, or an existing folder to write a dated archive into (default: the current folder)."),
        note: Option<String> = Arg::option().help("Your description of the problem, saved as description.txt in the archive."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DiagnosticsExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Write one .zip to send to whoever supports you.")
            .discussion(concat!("A release build's archive holds only Trail: its log files, the recent errors in them, and typed facts (versions, states, ids, counts) about ", this_host!(), "'s toolchain (macOS, Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of the last 7 days. No app name or id, project path, URL, device name, screen text or tool output. A development build's archive holds everything: also the unified log's Trail lines of the last hour, the raw tool output and the crash reports. It never starts the daemon and never copies its token, device credentials or app data."))
            .parses::<Self>()
    }
}

fn diagnostics_lines(export: &DiagnosticsExport) -> Vec<String> {
    let mut lines = vec![export.path.clone()];
    lines.extend(export.sections.iter().map(|section| {
        let status = match section.status {
            DiagnosticsSectionStatus::Collected => "collected",
            DiagnosticsSectionStatus::Skipped => "skipped",
            DiagnosticsSectionStatus::Failed => "failed",
        };
        let detail = section.detail.as_ref().map(|detail| format!(" ({detail})")).unwrap_or_default();
        format!("  {}: {status}{detail}", section.name)
    }));
    lines
}

#[async_trait]
impl TrailRun for DiagnosticsExportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "diagnostics.export";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let current = environment.current_directory();
            let destination =
                self.output.as_deref().map_or_else(|| current.clone(), |path| standardized_path(path, &current));
            let result = environment.export_diagnostics(Some(&destination), self.note.as_deref()).await?;
            printer.success(COMMAND, &result, self.json, &diagnostics_lines(&result).join("\n"))
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}
