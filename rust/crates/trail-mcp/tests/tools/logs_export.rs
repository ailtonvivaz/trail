//! `export_logs`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::LogArchiveExport;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session, property_names, set};

const TOOL: &str = "export_logs";

type Invocation = (String, Option<i64>, String);

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn archive() -> LogArchiveExport {
    model(json!({
        "path": "/tmp/archives/device-x.logarchive",
        "bytes": 3_145_728,
        "durationMilliseconds": 41_000,
        "metadata": metadata(),
    }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        self.log.push((device_id.into(), lookback_seconds, destination_directory.into()));
        Ok(archive())
    }
}

#[test]
fn it_is_its_own_tool_changing_and_get_logs_stays_read_only() {
    let published = tool(TOOL);
    assert!(!published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(!published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);
    assert!(tool("get_logs").annotations.read_only_hint);
}

#[test]
fn the_schemas_are_closed_and_ask_for_a_destination() {
    let published = tool(TOOL);
    let input = published.input_schema;
    assert_eq!(input["additionalProperties"], false);
    assert_eq!(input["required"], json!(["destinationDirectory"]));
    assert_eq!(property_names(&input), set(["destinationDirectory", "deviceId", "lookbackSeconds"]));
    let output = published.output_schema.unwrap();
    assert_eq!(output["additionalProperties"], false);
    let mut names = property_names(&output);
    names.remove("userDecision");
    assert_eq!(names, set(["bytes", "durationMilliseconds", "metadata", "path"]));
}

#[tokio::test]
async fn default_and_explicit_devices_dispatch_exactly_once_each() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:environment")).await;

    let by_default = session.call(TOOL, json!({ "destinationDirectory": "/tmp/archives" })).await;
    let arguments =
        json!({ "deviceId": "ios:explicit", "lookbackSeconds": 90, "destinationDirectory": "/tmp/archives" });
    let explicit = session.call(TOOL, arguments).await;

    let expected = serde_json::to_value(archive()).unwrap();
    assert_eq!(by_default.output(), &expected);
    assert_eq!(explicit.output(), &expected);
    assert_eq!(
        client.log.entries(),
        [
            ("ios:environment".to_owned(), None, "/tmp/archives".to_owned()),
            ("ios:explicit".to_owned(), Some(90), "/tmp/archives".to_owned()),
        ]
    );
}

#[tokio::test]
async fn the_output_conforms_to_its_closed_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client, Some("ios:environment")).await;
    let result = session.call(TOOL, json!({ "destinationDirectory": "/tmp/archives" })).await;
    assert_eq!(result.output()["path"], "/tmp/archives/device-x.logarchive");
    assert_eq!(result.output()["bytes"], 3_145_728);
}

#[tokio::test]
async fn a_missing_destination_and_unknown_fields_fail_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    assert!(session.call(TOOL, json!({})).await.is_error());
    session.call(TOOL, json!({ "destinationDirectory": "/tmp/a", "compress": true })).await.refusal();
    assert_eq!(client.log.entries(), []);
}
