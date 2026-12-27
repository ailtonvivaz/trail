//! `list_capabilities`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;
use trail_mcp::toolsets::HOW_TO_ENABLE;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session, property_names, set};

const TOOL: &str = "list_capabilities";

#[derive(Default)]
struct Client {
    refuses: bool,
    log: Log<String>,
}

fn report() -> ToolCapabilityReport {
    let unavailable = json!({
        "code": "logs_follow_unavailable",
        "message": "Only finite backfill is available.",
        "fields": [{ "key": "operation", "value": "follow" }],
    });
    model(json!({
        "providerId": "ios-simulator-tools",
        "deviceId": "ios:canonical",
        "sessionId": "session-capabilities",
        "generation": 3,
        "capabilities": [{
            "capabilityId": "logs",
            "status": "degraded",
            "operations": [
                { "operationId": "backfill", "status": "ready" },
                { "operationId": "follow", "status": "unavailable", "diagnostic": unavailable },
            ],
            "diagnostic": unavailable,
        }],
        "metadata": metadata(),
    }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        self.log.push(device_id.into());
        if self.refuses {
            return Err(TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "Unavailable."));
        }
        Ok(report())
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        Ok(TrailToolsetSettings::new([]))
    }
}

#[test]
fn the_schema_is_closed_exact_and_read_only() {
    let published = tool(TOOL);
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);

    let input = published.input_schema;
    assert_eq!(input["$schema"], DIALECT);
    assert_eq!(input["additionalProperties"], false);
    assert_eq!(property_names(&input), set(["deviceId"]));

    let output = published.output_schema.unwrap();
    assert_eq!(output["$schema"], DIALECT);
    assert_eq!(output["additionalProperties"], false);
    assert_eq!(
        output["required"],
        json!(["providerId", "deviceId", "sessionId", "generation", "capabilities", "metadata"])
    );
    let capability = &output["properties"]["capabilities"]["items"];
    assert_eq!(capability["additionalProperties"], false);
    assert_eq!(capability["required"], json!(["capabilityId", "status", "operations"]));
    let operation = &capability["properties"]["operations"]["items"];
    assert_eq!(operation["additionalProperties"], false);
    assert_eq!(operation["required"], json!(["operationId", "status"]));
    let diagnostic = &capability["properties"]["diagnostic"];
    assert_eq!(diagnostic["additionalProperties"], false);
    assert_eq!(diagnostic["required"], json!(["code", "message", "fields"]));
    assert_eq!(diagnostic["properties"]["fields"]["items"]["additionalProperties"], false);
}

#[tokio::test]
async fn dispatches_once_to_the_selected_device_and_preserves_the_report() {
    let client = Arc::new(Client::default());
    let mut session = Session::following(client.clone(), &[TOOL]).await;

    let result = session.call(TOOL, json!({ "deviceId": "ios:explicit" })).await;

    // The toolsets ride beside the report; the report itself is untouched.
    let mut fields: Value = result.output().clone();
    let fields = fields.as_object_mut().unwrap();
    let toolsets = fields.remove("toolsets").unwrap();
    let toolsets = toolsets.as_array().unwrap();
    assert_eq!(toolsets.len(), TrailToolset::ALL.len());
    assert_eq!(toolsets[0]["id"], "basic");
    assert_eq!(toolsets[0]["enabled"], true);
    assert_eq!(toolsets.last().unwrap()["enabled"], false);
    assert_eq!(fields.remove("howToEnable"), Some(json!(HOW_TO_ENABLE)));
    assert_eq!(Value::Object(fields.clone()), serde_json::to_value(report()).unwrap());
    assert_eq!(client.log.entries(), ["ios:explicit"]);
}

#[tokio::test]
async fn the_output_conforms_to_the_closed_output_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client, Some("ios:environment")).await;
    session.call(TOOL, json!({})).await.output();
}

#[tokio::test]
async fn invalid_arguments_fail_before_device_selection_or_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.call(TOOL, json!({ "deviceId": 1 })).await.refusal();
    let unknown = session.call(TOOL, json!({ "token": "secret" })).await;
    assert_eq!(unknown.refusal(), "Unknown argument: token.");
    assert_eq!(client.log.entries(), Vec::<String>::new());
}

#[tokio::test]
async fn capability_unavailability_is_delegated_once_without_fallback() {
    let client = Arc::new(Client { refuses: true, ..Client::default() });
    let mut session = Session::start(client.clone(), None).await;
    let result = session.call(TOOL, json!({})).await;
    assert_eq!(result.error()["code"], "capability_unavailable");
    assert_eq!(client.log.entries(), ["@started"]);
}
