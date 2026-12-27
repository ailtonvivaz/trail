//! `get_logs`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_api as api;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::LogBackfillResult;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session, property_names, set};

const TOOL: &str = "get_logs";

#[derive(Debug, Clone, PartialEq)]
struct Invocation {
    device: String,
    scope: api::LogBackfillScope,
    application: Option<String>,
    limit: i64,
    lookback_seconds: i64,
    source: Option<api::LogSource>,
}

#[derive(Default)]
struct Client {
    refuses: bool,
    log: Log<Invocation>,
}

fn backfill() -> LogBackfillResult {
    model(json!({
        "deviceId": "ios:canonical",
        "sessionId": "session-logs",
        "generation": 2,
        "scope": "application",
        "applicationId": "com.example.app",
        "limit": 41,
        "lookbackSeconds": 12,
        "entries": [{
            "raw": "2026-08-03 sample",
            "sourceTimestamp": "2026-08-03T10:00:00Z",
            "sourceLevel": "info",
            "severity": "info",
            "message": "sample",
            "tag": "Trail",
            "process": "Sample",
            "subsystem": "com.example.app",
            "category": "test",
            "processId": 42,
            "threadId": 7,
        }],
        "truncated": false,
        "droppedLineCount": 0,
        "diagnostics": [{
            "code": "logs_sample",
            "message": "Sample diagnostic.",
            "fields": [{ "key": "scope", "value": "application" }],
        }],
        "metadata": metadata(),
    }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn read_log_backfill(
        &self,
        device_id: &str,
        scope: api::LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
        source: Option<api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        self.log.push(Invocation {
            device: device_id.into(),
            scope,
            application: application_id.map(str::to_owned),
            limit,
            lookback_seconds,
            source,
        });
        if self.refuses {
            return Err(TrailClientError::new(TrailClientErrorCode::InvalidArgument, "Invalid bounds."));
        }
        Ok(backfill())
    }
}

#[test]
fn the_schema_is_closed_explicit_and_read_only() {
    let published = tool(TOOL);
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);

    let input = published.input_schema;
    assert_eq!(input["$schema"], DIALECT);
    assert_eq!(input["additionalProperties"], false);
    assert_eq!(input["required"], json!(["scope"]));
    assert_eq!(
        property_names(&input),
        set(["applicationId", "deviceId", "limit", "lookbackSeconds", "scope", "source"])
    );

    let output = published.output_schema.unwrap();
    assert_eq!(output["$schema"], DIALECT);
    assert_eq!(output["additionalProperties"], false);
    assert_eq!(output["properties"]["entries"]["items"]["additionalProperties"], false);
    let diagnostic = &output["properties"]["diagnostics"]["items"];
    assert_eq!(diagnostic["additionalProperties"], false);
    assert_eq!(diagnostic["required"], json!(["code", "message", "fields"]));
}

#[tokio::test]
async fn defaults_and_explicit_bounds_each_dispatch_exactly_once() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:environment")).await;

    let by_default = session.call(TOOL, json!({ "scope": "device" })).await;
    let arguments = json!({
        "deviceId": "ios:explicit",
        "scope": "application",
        "applicationId": "com.example.app",
        "limit": 41,
        "lookbackSeconds": 12,
    });
    // The session holds each answer to the closed output schema.
    let explicit = session.call(TOOL, arguments).await;

    let expected = serde_json::to_value(backfill()).unwrap();
    assert_eq!(by_default.output(), &expected);
    assert_eq!(explicit.output(), &expected);
    assert_eq!(
        client.log.entries(),
        [
            Invocation {
                device: "ios:environment".into(),
                scope: api::LogBackfillScope::Device,
                application: None,
                limit: 50,
                lookback_seconds: 30,
                source: None,
            },
            Invocation {
                device: "ios:explicit".into(),
                scope: api::LogBackfillScope::Application,
                application: Some("com.example.app".into()),
                limit: 41,
                lookback_seconds: 12,
                source: None,
            },
        ]
    );
}

#[tokio::test]
async fn structural_failures_occur_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({}),
        json!({ "scope": "stream" }),
        json!({ "scope": "device", "limit": "many" }),
        json!({ "scope": "device", "filter": "secret" }),
    ] {
        session.call(TOOL, arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn semantic_validation_remains_in_the_client() {
    let client = Arc::new(Client { refuses: true, ..Client::default() });
    let mut session = Session::start(client.clone(), None).await;

    let result = session
        .call(
            TOOL,
            json!({
                "scope": "device",
                "applicationId": "semantically-invalid-for-device-scope",
                "limit": 0,
                "lookbackSeconds": 0,
            }),
        )
        .await;

    assert_eq!(result.error()["code"], "invalid_argument");
    assert_eq!(
        client.log.entries(),
        [Invocation {
            device: "@started".into(),
            scope: api::LogBackfillScope::Device,
            application: Some("semantically-invalid-for-device-scope".into()),
            limit: 0,
            lookback_seconds: 0,
            source: None,
        }]
    );
}

struct PhoneClient;

#[async_trait]
impl TrailMcpClient for PhoneClient {
    async fn read_log_backfill(
        &self,
        _device_id: &str,
        _scope: api::LogBackfillScope,
        _application_id: Option<&str>,
        _limit: i64,
        _lookback_seconds: i64,
        _source: Option<api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        Ok(model(json!({
            "deviceId": "ios:phone",
            "sessionId": "session-logs",
            "generation": 1,
            "scope": "device",
            "limit": 10,
            "lookbackSeconds": 300,
            "entries": [],
            "truncated": false,
            "droppedLineCount": 0,
            "diagnostics": [{ "code": "ios_device_log_backfill_partial", "message": "Partial.", "fields": [] }],
            "coverageStart": "2025-11-24T16:00:00Z",
            "metadata": metadata(),
        })))
    }
}

#[tokio::test]
async fn the_coverage_start_of_a_physical_iphone_backfill_conforms() {
    let mut session = Session::start(Arc::new(PhoneClient), Some("ios:phone")).await;
    // The session holds the answer to the output schema.
    let result = session.call(TOOL, json!({ "scope": "device" })).await;
    assert!(result.output().get("coverageStart").is_some());
}
