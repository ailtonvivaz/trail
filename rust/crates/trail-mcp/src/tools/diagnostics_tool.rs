//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;

pub(crate) fn export_diagnostics() -> Tool {
    Tool {
        name: "export_diagnostics".into(),
        title: "Export Diagnostics".into(),
        description: "Writes one .zip to send to whoever supports Trail, same as `trail diagnostics export`: in a release build, only Trail: its log files, the recent errors in them, and typed facts (versions, states, ids, counts) about this Mac's toolchain (macOS, Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of the last 7 days; no app name or id, project path, URL, device name, screen text or tool output. A development build holds everything: also the unified log's Trail lines of the last hour, raw tool output and crash reports. It never starts the daemon and never includes its token, device credentials or app data. `note` is the user's description of the problem, saved as description.txt. `path` is an absolute .zip path or an existing folder (a dated name is used); without it the archive goes to Trail's data folder. An existing file is never replaced. Returns the archive's path and what each section holds.".into(),
        input_schema: schema::root_object(&[("note", schema::described_string("The user's description of the problem, in their words.")),("path", schema::described_string("Absolute path of the .zip to write, or of an existing folder to write it into."))], &[]),
        annotations: support::mutating_annotations("Export Diagnostics", false, false),
        output_schema: Some(schema::root_object(&[("path", schema::string()),("sections", schema::array(schema::object(&[("detail", schema::string()),("name", schema::string()),("status", schema::enumeration(&["collected","skipped","failed"]))], &["name","status"]))),("sizeBytes", schema::integer_range(Some(0), None))], &["path","sizeBytes","sections"])),
        meta: None,
    }
}
