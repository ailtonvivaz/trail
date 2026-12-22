//! `list_permissions`, `set_permission` and `reset_permissions`.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::daemon::tool;
use crate::more_support::{Log, Session, branches, operations, property_names, response_metadata, set};

const DEVICE: &str = "ios-simulator:permissions";
const APPLICATION: &str = "com.example.app";
const TOOLS: [&str; 3] = ["list_permissions", "set_permission", "reset_permissions"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    List(String, String),
    Set(String, String, PermissionKind, api::PermissionStatus),
    Reset(String, String),
}

#[derive(Default)]
struct Client {
    refuses: bool,
    log: Log<Invocation>,
}

fn permissions() -> AppPermissionsResult {
    AppPermissionsResult {
        device_id: DEVICE.into(),
        session_id: "session-permissions".into(),
        generation: 3,
        bundle_id: APPLICATION.into(),
        permissions: vec![AppPermission::new(
            PermissionKind::Camera,
            PermissionStatus::Granted,
            vec![PermissionStatus::NotDetermined, PermissionStatus::Denied, PermissionStatus::Granted],
            vec!["kTCCServiceCamera".into()],
            BTreeMap::from([(PermissionStatus::Granted, PermissionChangeImpact::AppRestart)]),
            Some("Restarts the app when changed.".into()),
        )],
        note: Some("Permissions read through TCC.".into()),
        metadata: response_metadata("permissions-correlation"),
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn list_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.log.push(Invocation::List(device_id.into(), bundle_id.into()));
        if self.refuses {
            return Err(TrailClientError::new(
                TrailClientErrorCode::CapabilityUnavailable,
                "Permissions are unavailable in this fixture.",
            ));
        }
        Ok(permissions())
    }

    async fn set_app_permission(
        &self,
        device_id: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        self.log.push(Invocation::Set(device_id.into(), bundle_id.into(), kind, status));
        Ok(permissions())
    }

    async fn reset_app_permissions(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.log.push(Invocation::Reset(device_id.into(), bundle_id.into()));
        Ok(permissions())
    }
}

#[tokio::test]
async fn dispatches_each_permissions_operation_exactly_once() {
    let cases = [
        (
            json!({ "operation": "list", "deviceId": DEVICE, "bundleId": APPLICATION }),
            Invocation::List(DEVICE.into(), APPLICATION.into()),
        ),
        (
            json!({
                "operation": "set", "deviceId": DEVICE, "bundleId": APPLICATION,
                "kind": "camera", "status": "granted",
            }),
            Invocation::Set(DEVICE.into(), APPLICATION.into(), PermissionKind::Camera, api::PermissionStatus::Granted),
        ),
        (
            json!({ "operation": "reset", "deviceId": DEVICE, "bundleId": APPLICATION }),
            Invocation::Reset(DEVICE.into(), APPLICATION.into()),
        ),
    ];
    for (arguments, invocation) in cases {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), Some("ios-simulator:environment")).await;
        // The session also holds every answer to the tool's closed output schema.
        let result = session.routed(&TOOLS, arguments).await;
        assert_eq!(result.output(), &serde_json::to_value(permissions()).unwrap());
        assert_eq!(client.log.entries(), [invocation]);
    }
}

#[tokio::test]
async fn application_id_names_the_app_and_bundle_id_still_works() {
    for arguments in [
        json!({ "operation": "list", "applicationId": APPLICATION }),
        json!({ "operation": "list", "bundleId": APPLICATION }),
        json!({ "operation": "list", "applicationId": APPLICATION, "bundleId": APPLICATION }),
    ] {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), None).await;
        session.routed(&TOOLS, arguments).await.output();
        assert_eq!(client.log.entries(), [Invocation::List("@started".into(), APPLICATION.into())]);
    }
    let mut session = Session::start(Arc::new(Client::default()), None).await;
    for arguments in [
        json!({ "operation": "list" }),
        json!({ "operation": "list", "applicationId": "com.a", "bundleId": "com.b" }),
    ] {
        assert!(session.routed(&TOOLS, arguments).await.is_error());
    }
}

#[tokio::test]
async fn uses_automatic_selection_without_a_preflight() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.routed(&TOOLS, json!({ "operation": "list", "bundleId": APPLICATION })).await.output();
    assert_eq!(client.log.entries(), [Invocation::List("@started".into(), APPLICATION.into())]);
}

#[tokio::test]
async fn delegates_semantic_bundle_validation_to_the_client() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    let identifier = "not a canonical bundle identifier";
    session.routed(&TOOLS, json!({ "operation": "list", "bundleId": identifier })).await;
    assert_eq!(client.log.entries(), [Invocation::List(DEVICE.into(), identifier.into())]);
}

#[tokio::test]
async fn typed_client_errors_flow_after_one_exact_dispatch() {
    let client = Arc::new(Client { refuses: true, ..Client::default() });
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    let result = session.routed(&TOOLS, json!({ "operation": "list", "bundleId": APPLICATION })).await;
    assert_eq!(result.error()["code"], "capability_unavailable");
    assert_eq!(client.log.entries(), [Invocation::List(DEVICE.into(), APPLICATION.into())]);
}

#[tokio::test]
async fn rejects_invalid_permissions_shapes_before_dispatch() {
    let invalid = [
        json!({ "bundleId": APPLICATION }),
        json!({ "operation": "grant", "bundleId": APPLICATION }),
        json!({ "operation": 1, "bundleId": APPLICATION }),
        json!({ "operation": "list", "bundleId": APPLICATION, "token": "must-not-pass" }),
        json!({ "operation": "list", "bundleId": APPLICATION, "status": "granted" }),
        json!({ "operation": "reset" }),
        json!({ "operation": "set", "bundleId": APPLICATION, "kind": "filesystem", "status": "granted" }),
        json!({ "operation": "set", "bundleId": APPLICATION, "kind": "camera", "status": "allowed" }),
    ];
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in invalid {
        session.routed(&TOOLS, arguments).await.refusal();
    }
    assert_eq!(client.log.entries(), []);
}

fn enum_words(schema: &Value) -> BTreeSet<String> {
    schema["enum"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_owned).collect()
}

#[test]
fn advertises_exact_enums_closed_variants_output_and_conservative_annotations() {
    let published = TOOLS.map(tool);
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 3);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    let words: BTreeSet<String> = inputs.iter().flat_map(|input| operations(input, "operation")).collect();
    assert_eq!(words, set(["list", "reset", "set"]));
    let setting = inputs.iter().find(|input| input["properties"]["operation"]["const"] == "set").unwrap();
    let kinds: BTreeSet<String> = PermissionKind::ALL.iter().map(|one| one.as_str().to_owned()).collect();
    assert_eq!(enum_words(&setting["properties"]["kind"]), kinds);
    let statuses: BTreeSet<String> = PermissionStatus::ALL.iter().map(|one| one.as_str().to_owned()).collect();
    assert_eq!(enum_words(&setting["properties"]["status"]), statuses);

    for one in &published {
        let output = one.output_schema.as_ref().unwrap();
        assert_eq!(output["additionalProperties"], false);
        let mut names = property_names(output);
        names.remove("userDecision");
        assert_eq!(
            names,
            set(["deviceID", "sessionID", "generation", "bundleID", "permissions", "note", "metadata"])
        );
        let permission = &output["properties"]["permissions"]["items"];
        assert_eq!(permission["additionalProperties"], false);
        assert_eq!(
            property_names(permission),
            set(["kind", "label", "status", "settableStatuses", "nativeIdentifiers", "impacts", "note"])
        );
        let impact = &permission["properties"]["impacts"]["items"];
        assert_eq!(impact["additionalProperties"], false);
        assert_eq!(property_names(impact), set(["status", "impact"]));
        assert_eq!(
            enum_words(&impact["properties"]["impact"]),
            set(["none", "app-restart", "springboard-restart"])
        );
    }
}
