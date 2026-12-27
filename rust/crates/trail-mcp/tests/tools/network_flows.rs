//! `list_network_flows`: one strict finite tool for list, detail and schema.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::{NetworkFlowQueryFilter, NetworkFlowQueryResult};
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
struct Invocation {
    device: Option<String>,
    traffic: String,
    operation: api::NetworkFlowQueryOperation,
    flow: Option<String>,
    limit: i64,
    filter: NetworkFlowQueryFilter,
}

struct Client {
    output: NetworkFlowQueryResult,
    log: Log<Invocation>,
}

fn client(output: Value) -> Arc<Client> {
    Arc::new(Client { output: model(output), log: Log::default() })
}

#[async_trait]
impl TrailMcpClient for Client {
    fn device_session_id(&self) -> Option<String> {
        Some("mcp-reader".into())
    }

    async fn query_network_flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: api::NetworkFlowQueryOperation,
        flow_id: Option<&str>,
        limit: i64,
        filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        self.log.push(Invocation {
            device: device_id.map(str::to_owned),
            traffic: traffic_id.into(),
            operation,
            flow: flow_id.map(str::to_owned),
            limit,
            filter,
        });
        Ok(self.output.clone())
    }
}

fn plain_result() -> Value {
    json!({
        "deviceId": "device-a",
        "trafficId": "traffic-a",
        "operation": "detail",
        "active": false,
        "droppedEventCount": 2,
        "flows": [{
            "flowId": "flow-a",
            "observedAt": "2026-08-03T12:00:00Z",
            "method": "GET",
            "url": "https://example.test/a",
            "status": 200,
            "eventKinds": ["request", "response"],
        }],
        "events": [],
        "schemas": [],
        "metadata": metadata(),
    })
}

fn detailed_result() -> Value {
    let reference = json!({
        "sha256": "a".repeat(64),
        "byteCount": 20,
        "capturedCount": 10,
        "mediaType": "application/json",
        "charset": "utf-8",
        "contentEncoding": "gzip",
        "filename": "body.json",
        "truncated": true,
    });
    json!({
        "deviceId": "device-a",
        "trafficId": "traffic-a",
        "operation": "detail",
        "active": true,
        "droppedEventCount": 2,
        "flows": [{
            "flowId": "flow-a",
            "observedAt": "2026-08-03T12:00:00Z",
            "method": "POST",
            "url": "https://example.test/a",
            "status": 503,
            "eventKinds": ["request", "response", "timing", "error"],
        }],
        "events": [{
            "kind": "error",
            "observedAt": "2026-08-03T12:00:01Z",
            "monotonicNanoseconds": 1_234,
            "method": "POST",
            "url": "https://example.test/a",
            "status": 503,
            "statusText": "Service Unavailable",
            "body": {
                "byteCount": 20,
                "capturedByteCount": 10,
                "truncated": true,
                "contentType": "application/json",
                "reference": reference,
            },
            "timing": {
                "totalMilliseconds": 42.5,
                "phases": [{ "kind": "wait", "startMilliseconds": 1, "durationMilliseconds": 40 }],
            },
            "failureStage": "response",
            "failureKind": "timeout",
            "errorCode": "timeout",
            "errorMessage": "The request timed out.",
        }],
        "schemas": [{
            "direction": "response",
            "contentType": "application/json",
            "schemaAvailable": false,
            "reason": "body_not_retained",
        }],
        "metadata": metadata(),
    })
}

#[tokio::test]
async fn list_detail_and_schema_share_one_strict_finite_tool() {
    let published = tool("list_network_flows");
    assert!(published.annotations.read_only_hint);
    let client = client(plain_result());
    let mut session = Session::start(client.clone(), Some("device-a")).await;

    let arguments = json!({ "operation": "detail", "trafficId": "traffic-a", "flowId": "flow-a" });
    let result = session.call("list_network_flows", arguments).await;

    assert_eq!(result.output(), &serde_json::to_value(&client.output).unwrap());
    assert_eq!(
        client.log.entries(),
        [Invocation {
            device: Some("@session:mcp-reader:device-a".into()),
            traffic: "traffic-a".into(),
            operation: api::NetworkFlowQueryOperation::Detail,
            flow: Some("flow-a".into()),
            limit: 20,
            filter: NetworkFlowQueryFilter::default(),
        }]
    );
}

#[tokio::test]
async fn list_detail_and_schema_outputs_conform_to_the_closed_output_schema() {
    let mut session = Session::start(client(detailed_result()), Some("device-a")).await;
    for arguments in [
        json!({ "operation": "list", "trafficId": "traffic-a" }),
        json!({ "operation": "detail", "trafficId": "traffic-a", "flowId": "flow-a" }),
        json!({ "operation": "schema", "trafficId": "traffic-a", "flowId": "flow-a" }),
    ] {
        // The session holds the answer to the output schema.
        session.call("list_network_flows", arguments).await.output();
    }
}

#[tokio::test]
async fn operation_shape_and_list_limit_fail_before_dispatch() {
    let client = client(plain_result());
    let mut session = Session::start(client.clone(), Some("device-a")).await;
    for arguments in [
        json!({ "operation": "detail", "trafficId": "traffic-a" }),
        json!({ "operation": "list", "trafficId": "traffic-a", "limit": 101 }),
    ] {
        session.call("list_network_flows", arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}
