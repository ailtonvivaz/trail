//! `get_app_data`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

const TOOL: &str = "get_app_data";
const APPLICATION: &str = "com.example.app";
const PREFERENCES: &str = "Library/Preferences/com.example.app.plist";
const DATABASE: &str = "Documents/sample.sqlite";

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Sources(String, String),
    Content(String, String, String),
    Table(String, String, String, String, i64, i64, bool),
}

#[derive(Default)]
struct Client {
    refuses: bool,
    log: Log<Invocation>,
}

fn base(source: Value) -> Value {
    let mut result = json!({
        "deviceId": "ios:canonical",
        "sessionId": "session-app-data",
        "generation": 5,
        "applicationId": APPLICATION,
        "truncated": false,
        "metadata": metadata(),
    });
    result.as_object_mut().unwrap().extend(source.as_object().unwrap().clone());
    result
}

fn sources() -> AppDataSourceList {
    model(base(json!({
        "sources": [{ "kind": "userDefaults", "name": "UserDefaults", "sourceId": PREFERENCES }],
        "note": "Read-only.",
    })))
}

fn content() -> AppDataContentResult {
    model(base(json!({
        "sourceId": PREFERENCES,
        "kind": "keyValue",
        "groups": [{
            "name": "standard",
            "entries": [{ "key": "theme", "value": "dark", "type": "string", "truncated": false }],
            "truncated": false,
        }],
        "tables": [{ "name": "items", "rowCount": 3, "internal": true }],
        "note": "Content read from the container.",
    })))
}

fn table() -> AppDataTableResult {
    model(base(json!({
        "sourceId": DATABASE,
        "table": "items",
        "columns": ["id", "name"],
        "rows": [["1", "sample"]],
        "totalRows": 1,
        "offset": 0,
        "note": "One row.",
    })))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        self.log.push(Invocation::Sources(device_id.into(), application_id.into()));
        if self.refuses {
            return Err(TrailClientError::new(TrailClientErrorCode::InvalidArgument, "Invalid application."));
        }
        Ok(sources())
    }

    async fn read_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        self.log.push(Invocation::Content(device_id.into(), application_id.into(), source_id.into()));
        Ok(content())
    }

    async fn read_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table_name: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailClientResult<AppDataTableResult> {
        self.log.push(Invocation::Table(
            device_id.into(),
            application_id.into(),
            source_id.into(),
            table_name.into(),
            offset,
            limit,
            include_internal,
        ));
        Ok(table())
    }
}

#[test]
fn input_variants_and_output_models_are_closed_and_explicit() {
    let published = tool(TOOL);
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);

    assert_eq!(published.input_schema["$schema"], DIALECT);
    let variants = published.input_schema["oneOf"].as_array().unwrap();
    assert_eq!(variants.len(), 3);
    for variant in variants {
        assert_eq!(variant["additionalProperties"], false);
        assert!(variant["properties"].get("operation").is_some());
        assert!(variant["properties"].get("deviceId").is_some());
    }

    let output = published.output_schema.unwrap();
    assert_eq!(output["$schema"], DIALECT);
    let outputs = output["anyOf"].as_array().unwrap();
    assert_eq!(outputs.len(), 3);
    for variant in outputs {
        assert_eq!(variant["additionalProperties"], false);
    }
    assert_eq!(outputs[0]["properties"]["sources"]["items"]["additionalProperties"], false);
    let group = &outputs[1]["properties"]["groups"]["items"];
    assert_eq!(group["additionalProperties"], false);
    assert_eq!(group["properties"]["entries"]["items"]["additionalProperties"], false);
    assert_eq!(outputs[1]["properties"]["tables"]["items"]["additionalProperties"], false);
}

#[tokio::test]
async fn sources_content_and_table_dispatch_one_exact_client_call() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:environment")).await;

    // The session holds every answer to the closed output schema.
    let listed = session
        .call(TOOL, json!({ "operation": "sources", "deviceId": "ios:explicit", "applicationId": APPLICATION }))
        .await;
    let read = session
        .call(TOOL, json!({ "operation": "content", "applicationId": APPLICATION, "sourceId": PREFERENCES }))
        .await;
    let rows = session
        .call(
            TOOL,
            json!({ "operation": "table", "applicationId": APPLICATION, "sourceId": DATABASE, "table": "items" }),
        )
        .await;
    let paged = session
        .call(
            TOOL,
            json!({
                "operation": "table", "deviceId": "ios:explicit", "applicationId": APPLICATION,
                "sourceId": DATABASE, "table": "metadata", "offset": 50, "limit": 25, "includeInternal": true,
            }),
        )
        .await;

    assert_eq!(listed.output(), &serde_json::to_value(sources()).unwrap());
    assert_eq!(read.output(), &serde_json::to_value(content()).unwrap());
    assert_eq!(rows.output(), &serde_json::to_value(table()).unwrap());
    paged.output();
    assert_eq!(
        client.log.entries(),
        [
            Invocation::Sources("ios:explicit".into(), APPLICATION.into()),
            Invocation::Content("ios:environment".into(), APPLICATION.into(), PREFERENCES.into()),
            Invocation::Table(
                "ios:environment".into(),
                APPLICATION.into(),
                DATABASE.into(),
                "items".into(),
                0,
                50,
                false,
            ),
            Invocation::Table(
                "ios:explicit".into(),
                APPLICATION.into(),
                DATABASE.into(),
                "metadata".into(),
                50,
                25,
                true,
            ),
        ]
    );
}

#[tokio::test]
async fn invalid_discriminants_shapes_and_variant_fields_fail_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({}),
        json!({ "operation": "delete", "applicationId": APPLICATION }),
        json!({ "operation": "sources" }),
        json!({ "operation": "sources", "applicationId": APPLICATION, "sourceId": "not-valid-for-this-variant" }),
        json!({ "operation": "content", "applicationId": APPLICATION }),
        json!({
            "operation": "table", "applicationId": APPLICATION, "sourceId": "sample.sqlite", "table": "items",
            "includeInternal": "yes",
        }),
        json!({
            "operation": "table", "applicationId": APPLICATION, "sourceId": "sample.sqlite", "table": "items",
            "token": "secret",
        }),
    ] {
        session.call(TOOL, arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn semantic_app_data_validation_is_delegated_exactly_once() {
    let client = Arc::new(Client { refuses: true, ..Client::default() });
    let mut session = Session::start(client.clone(), None).await;
    let result = session.call(TOOL, json!({ "operation": "sources", "applicationId": "" })).await;
    assert_eq!(result.error()["code"], "invalid_argument");
    assert_eq!(client.log.entries(), [Invocation::Sources("@started".into(), String::new())]);
}
