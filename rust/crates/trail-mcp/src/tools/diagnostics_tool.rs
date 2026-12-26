//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use serde::Deserialize;
use std::path::PathBuf;
use trail_base::this_host;
use trail_support_export::{DiagnosticsExport, DiagnosticsSectionStatus};

pub(crate) fn export_diagnostics() -> Tool {
    Tool {
        name: "export_diagnostics".into(),
        title: "Export Diagnostics".into(),
        description: concat!("Writes one .zip to send to whoever supports Trail, same as `trail diagnostics export`: in a release build, only Trail: its log files, the recent errors in them, and typed facts (versions, states, ids, counts) about ", this_host!(), "'s toolchain (macOS, Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of the last 7 days; no app name or id, project path, URL, device name, screen text or tool output. A development build holds everything: also the unified log's Trail lines of the last hour, raw tool output and crash reports. It never starts the daemon and never includes its token, device credentials or app data. `note` is the user's description of the problem, saved as description.txt. `path` is an absolute .zip path or an existing folder (a dated name is used); without it the archive goes to Trail's data folder. An existing file is never replaced. Returns the archive's path and what each section holds.").into(),
        input_schema: schema::root_object(&[("note", schema::described_string("The user's description of the problem, in their words.")),("path", schema::described_string("Absolute path of the .zip to write, or of an existing folder to write it into."))], &[]),
        annotations: support::mutating_annotations("Export Diagnostics", false, false),
        output_schema: Some(schema::root_object(&[("path", schema::string()),("sections", schema::array(schema::object(&[("detail", schema::string()),("name", schema::string()),("status", schema::enumeration(&["collected","skipped","failed"]))], &["name","status"]))),("sizeBytes", schema::integer_range(Some(0), None))], &["path","sizeBytes","sections"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("export_diagnostics", run);
}

#[derive(Deserialize)]
struct Arguments {
    path: Option<String>,
    note: Option<String>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["path", "note"])?;
    let destination = arguments.path.map(PathBuf::from);
    if destination.as_ref().is_some_and(|path| !path.is_absolute()) {
        return refuse("path must be absolute.");
    }
    let export = context.client.export_diagnostics(destination.as_deref(), arguments.note.as_deref()).await?;
    answer(&summary(&export), &export)
}

fn summary(export: &DiagnosticsExport) -> String {
    let failed: Vec<&str> = export
        .sections
        .iter()
        .filter(|section| section.status == DiagnosticsSectionStatus::Failed)
        .map(|section| section.name.as_str())
        .collect();
    let tail = if failed.is_empty() { String::new() } else { format!(" Failed sections: {}.", failed.join(", ")) };
    format!("Wrote {} ({} bytes).{tail}", export.path, export.size_bytes)
}
