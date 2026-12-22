//! `get_network_condition`, `set_network_condition` and `export_network_flows`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::daemon::{model, tool};
use crate::more_support::{Log, Session, response_metadata, route};
use crate::schema;

const CONDITION_TOOLS: [&str; 2] = ["get_network_condition", "set_network_condition"];
const EXPORT: &str = "export_network_flows";
const BODY: &[u8] = br#"{"ok":true}"#;
const BODY_SHA256: &str = "4062edaf750fb8074e7e83e0c9028c94e32468a8b6f1614774328ef045150f93";
const HAR: &[u8] = br#"{"log":{"version":"1.2","entries":[]}}"#;

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    State(String),
    Apply(String, NetworkCondition),
    Clear(String),
    Reconcile(String),
    Body(String, String, NetworkBodyDirection),
    Har(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn state(traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
    let condition = NetworkCondition::preset(NetworkConditionProfile::ThreeG).unwrap();
    Ok(NetworkConditionState::new(traffic_id, condition, 2, response_metadata("condition")).unwrap())
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn network_condition_state(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.log.push(Invocation::State(traffic_id.into()));
        state(traffic_id)
    }

    async fn apply_network_condition(
        &self,
        traffic_id: &str,
        condition: &NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        self.log.push(Invocation::Apply(traffic_id.into(), *condition));
        state(traffic_id)
    }

    async fn clear_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.log.push(Invocation::Clear(traffic_id.into()));
        state(traffic_id)
    }

    async fn reconcile_network_condition(&self, traffic_id: &str) -> TrailClientResult<NetworkConditionState> {
        self.log.push(Invocation::Reconcile(traffic_id.into()));
        state(traffic_id)
    }

    async fn read_network_flow_body(
        &self,
        traffic_id: &str,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        self.log.push(Invocation::Body(traffic_id.into(), flow_id.into(), direction));
        let reference: NetworkBodyReference = model(json!({
            "sha256": BODY_SHA256,
            "byteCount": BODY.len(),
            "capturedCount": BODY.len(),
            "mediaType": "application/json",
            "truncated": false,
        }));
        let version = response_metadata("body").protocol_version;
        Ok(NetworkBodyReadResult::new(traffic_id, reference, BODY.to_vec(), version).unwrap())
    }

    async fn export_network_har(&self, traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        self.log.push(Invocation::Har(traffic_id.into()));
        let version = response_metadata("har").protocol_version;
        Ok(NetworkHARExportResult::new(traffic_id, HAR.to_vec(), version).unwrap())
    }
}

#[tokio::test]
async fn condition_operations_dispatch_once_and_presets_reject_custom_values() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    for arguments in [
        json!({ "operation": "status", "trafficId": "traffic-one" }),
        json!({ "operation": "apply", "trafficId": "traffic-one", "profile": "3g" }),
        json!({
            "operation": "apply", "trafficId": "traffic-one", "profile": "custom",
            "downKbps": 500, "latencyMs": 300, "loss": 0.1,
        }),
        json!({ "operation": "clear", "trafficId": "traffic-one" }),
        json!({ "operation": "reconcile", "trafficId": "traffic-one" }),
    ] {
        let name = route(&CONDITION_TOOLS, &arguments);
        assert_eq!(schema::violations(&arguments, &tool(name).input_schema), Vec::<String>::new());
        session.call(name, arguments).await.output();
    }
    for arguments in [
        json!({ "operation": "apply", "trafficId": "traffic-one", "profile": "3g", "downKbps": 1 }),
        json!({ "operation": "status", "trafficId": "c", "profile": "3g" }),
    ] {
        session.routed(&CONDITION_TOOLS, arguments).await.refusal();
    }

    let custom = NetworkCondition::new(NetworkConditionProfile::Custom, 500, 0, 300, 0.1, false).unwrap();
    assert_eq!(
        client.log.entries(),
        [
            Invocation::State("traffic-one".into()),
            Invocation::Apply(
                "traffic-one".into(),
                NetworkCondition::preset(NetworkConditionProfile::ThreeG).unwrap(),
            ),
            Invocation::Apply("traffic-one".into(), custom),
            Invocation::Clear("traffic-one".into()),
            Invocation::Reconcile("traffic-one".into()),
        ]
    );
}

#[tokio::test]
async fn a_text_body_comes_back_inline_and_the_default_direction_is_the_response() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "body", "trafficId": "traffic-one", "flowId": "flow-1" });

    let result = session.call(EXPORT, arguments).await;

    assert_eq!(result.output()["text"], r#"{"ok":true}"#);
    assert!(result.output().get("base64").is_none());
    assert_eq!(
        client.log.entries(),
        [Invocation::Body("traffic-one".into(), "flow-1".into(), NetworkBodyDirection::Response)]
    );
}

#[tokio::test]
async fn body_and_har_are_written_to_an_absolute_path_never_over_a_file_without_overwrite() {
    let directory = tempfile::tempdir().unwrap();
    let body_path = directory.path().join("body.json").display().to_string();
    let har_path = directory.path().join("traffic.har").display().to_string();
    let mut session = Session::start(Arc::new(Client::default()), None).await;

    let arguments = json!({
        "operation": "body", "trafficId": "traffic-one", "flowId": "flow-1",
        "direction": "request", "path": body_path,
    });
    let body = session.call(EXPORT, arguments).await;
    let har_arguments: Value = json!({ "operation": "har", "trafficId": "traffic-one", "path": har_path });
    let har = session.call(EXPORT, har_arguments.clone()).await;

    assert_eq!(body.output()["path"], json!(body_path));
    assert_eq!(std::fs::read(&body_path).unwrap(), BODY);
    assert_eq!(har.output()["byteCount"], json!(HAR.len()));
    assert_eq!(std::fs::read(&har_path).unwrap(), HAR);
    assert!(session.call(EXPORT, har_arguments.clone()).await.is_error());
    let mut overwriting = har_arguments;
    overwriting["overwrite"] = json!(true);
    session.call(EXPORT, overwriting).await.output();
}

#[tokio::test]
async fn export_rejects_a_relative_path_and_a_har_without_a_path_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({ "operation": "har", "trafficId": "traffic-one" }),
        json!({ "operation": "har", "trafficId": "traffic-one", "path": "traffic.har" }),
        json!({ "operation": "body", "trafficId": "traffic-one" }),
        json!({ "operation": "body", "trafficId": "traffic-one", "flowId": "f", "direction": "both" }),
    ] {
        let result = session.call(EXPORT, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}
