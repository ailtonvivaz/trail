//! The accessibility tools: the tree and hit test, the settings and the service restart.

use std::collections::BTreeSet;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::{self, DIALECT};

use crate::tools::daemon::{model, tool};
use crate::tools::fixtures::full_geometry;
use crate::tools::more_support::{Log, Session, branches, property_names, response_metadata, set};

const DEVICE: &str = "ios-simulator:accessibility-device";
const ENVIRONMENT_DEVICE: &str = "ios-simulator:accessibility-environment";
const TOOLS: [&str; 4] = [
    "get_accessibility_tree",
    "get_accessibility_settings",
    "set_accessibility_settings",
    "restart_accessibility_service",
];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Tree(String, api::AccessibilityTreeDetail, Option<String>),
    HitTest(String, NormalizedPoint),
    Settings(String, api::AccessibilitySettingsReadMode),
    Apply(String, api::AccessibilitySettingKey, String),
    Restore(String, Vec<AccessibilitySettingState>),
    Restart(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
    /// The tree to answer with, in place of [`tree`].
    elements: Option<Value>,
    stays_down: bool,
}

/// A result of one device's accessibility: the fields every result carries, plus `fields`.
fn result<T: serde::de::DeserializeOwned>(fields: Value) -> T {
    let mut result = json!({
        "deviceId": DEVICE,
        "sessionId": "session-accessibility",
        "generation": 3,
        "metadata": serde_json::to_value(response_metadata("mcp-accessibility-test")).unwrap(),
    });
    result.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    model(result)
}

fn elements() -> Value {
    json!([{
        "id": "e0",
        "role": "application",
        "label": "Sample",
        "frame": { "x": 0, "y": 0, "width": 1, "height": 1 },
        "children": [{
            "id": "e3",
            "role": "switch",
            "label": "Wi-Fi",
            "frame": { "x": 0.05, "y": 0.2, "width": 0.9, "height": 0.05 },
            "traits": ["checkable", "checked"],
            "readingOrder": 1,
        }],
    }])
}

fn tree(elements: Value, element_count: i64, full: bool) -> AccessibilityTreeResult {
    let mut fields = json!({
        "schemaVersion": 1,
        "platform": "ios",
        "applicationId": "com.example.app",
        "detail": if full { "full" } else { "standard" },
        "screen": { "width": 402, "height": 874 },
        "observedTraits": ["heading", "checkable", "checked", "selected", "disabled", "secure"],
        "elementCount": element_count,
        "collapsedElements": 2,
        "elements": elements,
    });
    if full {
        fields["geometry"] = full_geometry();
    }
    result(fields)
}

fn hit_test() -> AccessibilityHitTestResult {
    result(json!({
        "point": { "x": 0.25, "y": 0.75 },
        "geometry": full_geometry(),
        "node": {
            "index": 1,
            "parentIndex": 0,
            "depth": 1,
            "role": "AXButton",
            "subrole": "AXToggle",
            "label": "Sign in",
            "identifier": "sign-in",
            "value": "on",
            "help": "Signs the user in",
            "placeholder": "Email",
            "roleDescription": "button",
            "frameInScreenPoints": { "x": 10, "y": 20, "width": 100, "height": 44 },
            "enabled": true,
            "focused": true,
            "selected": false,
            "traitsRaw": 8,
            "secure": true,
        },
    }))
}

fn settings() -> AccessibilitySettingsResult {
    result(json!({
        "mode": "full",
        "catalog": [{
            "key": "appearance",
            "kind": "choice",
            "acceptedValues": ["light", "dark"],
            "note": "Follows the system appearance.",
        }],
        "settings": [{ "key": "appearance", "value": "dark", "supported": true, "reason": "Reported by the provider." }],
    }))
}

fn mutation() -> AccessibilitySettingMutationResult {
    result(json!({
        "previous": { "key": "reduce-motion", "value": "false", "supported": true },
        "current": { "key": "reduce-motion", "value": "true", "supported": true },
    }))
}

fn restart(recovered: bool) -> AccessibilityServiceRestartResult {
    result(json!({ "recovered": recovered, "elapsedMilliseconds": 5_000 }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn capture_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        _include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        self.log.push(Invocation::Tree(device_id.into(), detail, application_id.map(str::to_owned)));
        let full = detail == api::AccessibilityTreeDetail::Full;
        Ok(match &self.elements {
            Some(big) => tree(big.clone(), 2_001, full),
            None => tree(elements(), 2, full),
        })
    }

    async fn accessibility_hit_test(
        &self,
        device_id: &str,
        point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        self.log.push(Invocation::HitTest(device_id.into(), point));
        Ok(hit_test())
    }

    async fn accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.log.push(Invocation::Settings(device_id.into(), mode));
        Ok(settings())
    }

    async fn apply_accessibility_setting(
        &self,
        device_id: &str,
        key: api::AccessibilitySettingKey,
        value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        self.log.push(Invocation::Apply(device_id.into(), key, value.into()));
        Ok(mutation())
    }

    async fn restore_accessibility_settings(
        &self,
        device_id: &str,
        restored: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.log.push(Invocation::Restore(device_id.into(), restored.to_vec()));
        Ok(settings())
    }

    async fn restart_accessibility_service(
        &self,
        device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        self.log.push(Invocation::Restart(device_id.into()));
        Ok(restart(!self.stays_down))
    }
}

async fn session(client: &Arc<Client>, environment_device_id: &str) -> Session {
    Session::start(client.clone(), Some(environment_device_id)).await
}

#[tokio::test]
async fn all_six_operations_are_dispatched_exactly_once_without_preflight() {
    let client = Arc::new(Client::default());
    let mut session = session(&client, ENVIRONMENT_DEVICE).await;
    let restore = json!([
        { "key": "bold-text", "value": "true", "supported": true },
        { "key": "appearance", "value": "dark", "supported": true },
    ]);
    let calls = [
        json!({ "operation": "tree" }),
        json!({ "operation": "hit_test", "deviceId": DEVICE, "point": { "x": 0.25, "y": 0.75 } }),
        json!({ "operation": "settings", "deviceId": DEVICE }),
        // The adapter deliberately does not validate accepted catalog values.
        json!({
            "operation": "apply_setting",
            "deviceId": DEVICE,
            "key": "reduce-motion",
            "value": "future-provider-value",
        }),
        // Deliberately noncanonical: ordering and full-snapshot semantics belong to the client.
        json!({ "operation": "restore_settings", "deviceId": DEVICE, "settings": restore.clone() }),
        json!({ "operation": "restart_service", "deviceId": DEVICE }),
    ];
    let mut outputs = Vec::new();
    for arguments in calls {
        outputs.push(session.routed(&TOOLS, arguments).await.output().clone());
    }

    assert_eq!(
        Value::from(outputs),
        json!([tree(elements(), 2, false), hit_test(), settings(), mutation(), settings(), restart(true)])
    );
    let restored: Vec<AccessibilitySettingState> = model(restore);
    assert_eq!(
        client.log.entries(),
        [
            Invocation::Tree(ENVIRONMENT_DEVICE.into(), api::AccessibilityTreeDetail::Standard, None),
            Invocation::HitTest(DEVICE.into(), NormalizedPoint::new(0.25, 0.75).unwrap()),
            Invocation::Settings(DEVICE.into(), api::AccessibilitySettingsReadMode::Full),
            Invocation::Apply(
                DEVICE.into(),
                api::AccessibilitySettingKey::ReduceMotion,
                "future-provider-value".into(),
            ),
            Invocation::Restore(DEVICE.into(), restored),
            Invocation::Restart(DEVICE.into()),
        ]
    );
}

#[tokio::test]
async fn restart_service_takes_no_argument_but_the_device_and_says_whether_the_service_came_back() {
    let client = Arc::new(Client { stays_down: true, ..Client::default() });
    let mut session = session(&client, DEVICE).await;
    let result = session.routed(&TOOLS, json!({ "operation": "restart_service" })).await;
    assert_eq!(result.output()["recovered"], false);
    assert_eq!(result.output()["elapsedMilliseconds"], 5_000);
    assert!(result.text().contains("did not answer again"));
    for arguments in [
        json!({ "operation": "restart_service", "key": "appearance" }),
        json!({ "operation": "restart_service", "settings": [] }),
    ] {
        assert!(session.routed(&TOOLS, arguments).await.is_error());
    }
    assert_eq!(client.log.entries(), [Invocation::Restart(DEVICE.into())]);
}

fn operation_constants(schema: &Value) -> Vec<String> {
    branches(schema)
        .iter()
        .filter_map(|branch| branch["properties"]["operation"]["const"].as_str().map(str::to_owned))
        .collect()
}

#[test]
fn restart_service_is_published_on_its_own_mutating_tool_never_on_a_read_only_one() {
    let [tree, settings, mutating, restart] = TOOLS.map(tool);
    assert!(!mutating.annotations.read_only_hint);
    assert!(!restart.annotations.read_only_hint);
    assert!(tree.annotations.read_only_hint);
    assert!(settings.annotations.read_only_hint);
    assert_eq!(operation_constants(&mutating.input_schema), ["apply_setting", "restore_settings"]);
    assert_eq!(operation_constants(&tree.input_schema), ["tree", "hit_test"]);
}

fn owned(names: &[&str]) -> BTreeSet<String> {
    names.iter().map(|name| (*name).to_owned()).collect()
}

fn required(schema: &Value) -> BTreeSet<String> {
    schema["required"].as_array().unwrap().iter().map(|name| name.as_str().unwrap().to_owned()).collect()
}

#[test]
fn the_tools_advertise_closed_discriminated_inputs_and_exact_result_alternatives() {
    // The server adds `userDecision` to what the tools declare.
    let property_names = |schema: &Value| {
        let mut names = property_names(schema);
        names.remove("userDecision");
        names
    };
    let published = TOOLS.map(tool);
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 6);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    let words: Vec<String> = published.iter().flat_map(|one| operation_constants(&one.input_schema)).collect();
    assert_eq!(words, ["tree", "hit_test", "settings", "apply_setting", "restore_settings", "restart_service"]);
    assert_eq!(inputs[1]["properties"]["point"]["additionalProperties"], false);
    assert_eq!(inputs[4]["properties"]["settings"]["items"]["additionalProperties"], false);

    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    let mut results: Vec<Value> = Vec::new();
    for mut result in outputs.iter().flat_map(branches) {
        result.as_object_mut().unwrap().remove("$schema");
        if !results.contains(&result) {
            results.push(result);
        }
    }
    assert_eq!(results.len(), 6);
    assert!(results.iter().all(|result| result["additionalProperties"] == false));

    // Each alternative is told apart by a property only it has.
    let alternative =
        |marker: &str| results.iter().find(|result| result["properties"].get(marker).is_some()).unwrap().clone();
    let expect = |marker: &str, properties: &[&str], mandatory: &[&str]| {
        let result = alternative(marker);
        assert_eq!(property_names(&result), owned(properties), "{marker}");
        assert_eq!(required(&result), owned(mandatory), "{marker}");
    };

    let tree = alternative("elements");
    assert_eq!(
        property_names(&tree),
        set([
            "deviceId",
            "sessionId",
            "generation",
            "schemaVersion",
            "platform",
            "applicationId",
            "detail",
            "screen",
            "observedTraits",
            "elementCount",
            "collapsedElements",
            "offscreenElements",
            "keyboardElements",
            "systemElements",
            "layers",
            "filter",
            "truncation",
            "geometry",
            "elements",
            "metadata",
        ])
    );
    assert_eq!(
        required(&tree),
        set([
            "deviceId",
            "sessionId",
            "generation",
            "schemaVersion",
            "platform",
            "detail",
            "screen",
            "observedTraits",
            "elementCount",
            "elements",
            "metadata",
        ])
    );
    assert_eq!(
        required(&alternative("reason")),
        set([
            "deviceId",
            "sessionId",
            "generation",
            "schemaVersion",
            "platform",
            "detail",
            "elementCount",
            "path",
            "byteCount",
            "reason",
            "metadata",
        ])
    );
    let common = ["deviceId", "sessionId", "generation", "metadata"];
    let with = |more: &[&'static str]| [&common[..], more].concat();
    expect("node", &with(&["point", "geometry", "node"]), &with(&["point", "geometry"]));
    let settings = with(&["mode", "catalog", "settings"]);
    expect("catalog", &settings, &settings);
    let mutation = with(&["previous", "current"]);
    expect("previous", &mutation, &mutation);
    let restarted = with(&["recovered", "elapsedMilliseconds"]);
    expect("recovered", &restarted, &restarted);

    assert_eq!(tree["properties"]["elements"]["items"]["additionalProperties"], false);
    assert_eq!(tree["properties"]["geometry"]["additionalProperties"], false);
}

#[tokio::test]
async fn tree_forwards_detail_and_application_id_and_answers_inline_under_the_budget() {
    let client = Arc::new(Client::default());
    let mut session = session(&client, ENVIRONMENT_DEVICE).await;
    let arguments = json!({ "operation": "tree", "detail": "full", "applicationId": "com.example.app" });
    let result = session.routed(&TOOLS, arguments).await;
    let output = result.output();
    assert!(output.get("elements").is_some());
    assert_eq!(output["detail"], "full");
    assert!(output.get("path").is_none());
    assert_eq!(
        client.log.entries(),
        [Invocation::Tree(
            ENVIRONMENT_DEVICE.into(),
            api::AccessibilityTreeDetail::Full,
            Some("com.example.app".into()),
        )]
    );
}

#[tokio::test]
async fn a_tree_over_the_structured_content_budget_goes_to_a_file_never_cut() {
    let label = "x".repeat(200);
    let wide: Vec<Value> = (0..2_000)
        .map(|index| json!({ "id": format!("e{}", index + 1), "role": "text", "label": label, "readingOrder": index + 1 }))
        .collect();
    let big = json!([{ "id": "e0", "role": "application", "children": wide }]);
    let client = Arc::new(Client { elements: Some(big.clone()), ..Client::default() });
    let mut session = session(&client, ENVIRONMENT_DEVICE).await;

    let result = session.routed(&TOOLS, json!({ "operation": "tree" })).await;

    let output = result.output();
    assert!(output.get("elements").is_none());
    assert_eq!(output["reason"], "too_large");
    assert_eq!(output["elementCount"], 2_001);
    let path = output["path"].as_str().unwrap();
    let written: AccessibilityTreeResult = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    std::fs::remove_file(path).unwrap();
    assert!(written == tree(big, 2_001, false));
}

#[tokio::test]
async fn the_read_only_tree_never_takes_a_caller_chosen_path() {
    let client = Arc::new(Client::default());
    let mut session = session(&client, ENVIRONMENT_DEVICE).await;
    for arguments in
        [json!({ "operation": "tree", "path": "/tmp/x.json" }), json!({ "operation": "tree", "overwrite": true })]
    {
        assert!(session.routed(&TOOLS, arguments).await.is_error());
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn children_point_back_to_the_element_schema_in_the_tool_that_returns_a_tree() {
    const POINTER: &str = "#/anyOf/0/properties/elements/items";
    let published = tool("get_accessibility_tree").output_schema.unwrap();
    let element = published.pointer(&POINTER[1..]).expect("the pointer reaches a schema");
    assert!(element["properties"].get("readingOrder").is_some());
    assert_eq!(element["properties"]["children"], schema::array(json!({ "$ref": POINTER })));
}

#[tokio::test]
async fn branch_and_nested_shape_errors_are_rejected_without_calling_the_client() {
    let client = Arc::new(Client::default());
    let mut session = session(&client, DEVICE).await;
    for arguments in [
        json!({ "operation": "unknown" }),
        json!({ "operation": "tree", "point": { "x": 0.5, "y": 0.5 } }),
        json!({ "operation": "hit_test", "point": { "x": 0.5, "y": 0.5, "z": 0 } }),
        json!({ "operation": "apply_setting", "key": "appearance" }),
        json!({ "operation": "restore_settings", "settings": "not-an-array" }),
        json!({
            "operation": "restore_settings",
            "settings": [{ "key": "appearance", "supported": true, "unexpected": "value" }],
        }),
    ] {
        assert!(session.routed(&TOOLS, arguments).await.is_error());
    }
    assert_eq!(client.log.entries(), []);
}
