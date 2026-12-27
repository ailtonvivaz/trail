//! `export_diagnostics`.

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_mcp::client::TrailMcpClient;
use trail_support_export::{DiagnosticsExport, DiagnosticsSection, DiagnosticsSectionStatus};

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session};

type Invocation = (Option<String>, Option<String>);

/// Answers an export to the destination it was given, or the archive a test fixed.
#[derive(Default)]
struct Client {
    fixed: Option<DiagnosticsExport>,
    log: Log<Invocation>,
}

fn section(name: &str, status: DiagnosticsSectionStatus, detail: Option<&str>) -> DiagnosticsSection {
    DiagnosticsSection { name: name.into(), status, detail: detail.map(str::to_owned) }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        let destination = destination.map(|path| path.display().to_string());
        self.log.push((destination.clone(), note.map(str::to_owned)));
        Ok(self.fixed.clone().unwrap_or_else(|| DiagnosticsExport {
            path: destination.unwrap_or_else(|| "/tmp/trail-diagnostics.zip".into()),
            size_bytes: 1_024,
            sections: vec![section("logs", DiagnosticsSectionStatus::Collected, Some("2 files"))],
        }))
    }
}

#[tokio::test]
async fn writes_where_it_is_told_or_to_trails_data_folder_and_answers_inside_its_schema() {
    let published = tool("export_diagnostics");
    assert!(!published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);

    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let path = if cfg!(windows) { "C:/Users/dev/for-support.zip" } else { "/Users/dev/Desktop/for-support.zip" };
    let named = session.call("export_diagnostics", json!({ "path": path })).await;
    assert_eq!(named.output()["path"], path);
    let note = "Mirror freezes after a minute.";
    session.call("export_diagnostics", json!({ "note": note })).await.output();

    assert_eq!(client.log.entries(), [(Some(path.to_owned()), None), (None, Some(note.to_owned()))]);
}

#[tokio::test]
async fn a_relative_path_or_an_unknown_argument_is_refused_before_anything_is_written() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.call("export_diagnostics", json!({ "path": "diagnostics.zip" })).await.refusal();
    session.call("export_diagnostics", json!({ "overwrite": true })).await.refusal();
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn the_summary_names_the_archive_and_the_sections_that_failed() {
    let client = Arc::new(Client {
        fixed: Some(DiagnosticsExport {
            path: "/tmp/x.zip".into(),
            size_bytes: 10,
            sections: vec![
                section("logs", DiagnosticsSectionStatus::Collected, None),
                section("oslog", DiagnosticsSectionStatus::Failed, Some("exited 1")),
            ],
        }),
        ..Client::default()
    });
    let mut session = Session::start(client, None).await;
    let result = session.call("export_diagnostics", json!({})).await;
    assert_eq!(result.text(), "Wrote /tmp/x.zip (10 bytes). Failed sections: oslog.");
}
