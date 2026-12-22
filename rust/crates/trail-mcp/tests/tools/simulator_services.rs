//! `get_simulator_services`, `set_simulator_services` and `restore_simulator_services`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::daemon::{model, tool};
use crate::more_support::{Log, Session};

const DEVICE: &str = "ios:one";
const TOOLS: [&str; 3] = ["get_simulator_services", "set_simulator_services", "restore_simulator_services"];

#[derive(Default)]
struct Client {
    profile: Value,
    changes: Log<(TrailSimulatorProfileChange, Option<String>)>,
}

fn stock_profile() -> Value {
    json!({ "slimEnabled": true, "deviceID": DEVICE, "notices": [] })
}

fn profile_with_notice() -> Value {
    json!({
        "slimEnabled": true,
        "deviceID": DEVICE,
        "settings": { "slimEnabled": true, "enabledFeatures": [], "disabledFeatures": [], "keepLabels": [] },
        "state": {
            "condition": "slim",
            "phase": "boot",
            "desiredDisabled": [],
            "effectiveDisabled": ["com.apple.newsd"],
            "lost": [],
            "runningButDisabled": [],
            "missingInRuntime": [],
            "liveEnabledFeatures": [],
            "catalogVersion": 1,
            "runtimeBuild": "24B114",
        },
        "notices": [{
            "feature": "photos-library",
            "origin": "action",
            "evidence": "add-media",
            "raisedAt": "2026-09-21T14:13:20Z",
        }],
    })
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        let feature = |id: &str, group: &str, label: &str| {
            json!({
                "id": id, "group": group, "requires": [], "labels": [label],
                "hidden": false, "absenceProves": false, "isDeviceFeature": false,
            })
        };
        Ok(model(json!({
            "version": 1,
            "validatedRuntimeBuilds": ["24B114"],
            "features": [
                feature("photos-library", "media", "com.apple.assetsd"),
                feature("push", "notifications", "com.apple.apsd"),
            ],
        })))
    }

    async fn simulator_profile(
        &self,
        _device_id: Option<&str>,
        _bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Ok(model(self.profile.clone()))
    }

    async fn change_simulator_profile(
        &self,
        change: TrailSimulatorProfileChange,
        device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        self.changes.push((change, device_id.map(str::to_owned)));
        Ok(model(stock_profile()))
    }

    async fn measure_simulator_profile(
        &self,
        device_id: &str,
        _top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        Ok(model(json!({
            "deviceID": device_id,
            "booted": true,
            "processCount": 112,
            "physicalFootprintBytes": 3_221_225_472_u64,
            "heaviest": [],
            "hostLoadAverage1m": 4.2,
            "hostSwapUsedBytes": 0,
        })))
    }
}

fn client(profile: Value) -> Arc<Client> {
    Arc::new(Client { profile, ..Client::default() })
}

async fn session(client: &Arc<Client>) -> Session {
    Session::start(client.clone(), Some(DEVICE)).await
}

/// The changes asked for, after calling the tools with `calls`.
async fn changes(calls: &[Value]) -> (Vec<TrailSimulatorProfileChange>, Vec<String>) {
    let client = client(stock_profile());
    let mut session = session(&client).await;
    let mut texts = Vec::new();
    for arguments in calls {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        result.output();
        texts.push(result.text());
    }
    (client.changes.entries().into_iter().map(|(change, _)| change).collect(), texts)
}

#[test]
fn the_tool_tells_the_agent_to_ask_the_person_before_turning_a_service_on() {
    let change = tool("set_simulator_services").description;
    assert!(change.contains("Ask the person before turning anything on or off"));
    let reading = tool("get_simulator_services").description;
    assert!(reading.contains("simulator_feature_disabled"));
    assert!(reading.contains("only after the person says yes"));
}

#[tokio::test]
async fn reading_the_catalog_needs_no_device() {
    let mut session = Session::start(client(stock_profile()), None).await;
    let result = session.routed(&TOOLS, json!({ "operation": "catalog" })).await;
    assert!(result.text().contains("Catalog v1: 2 features."));
}

#[tokio::test]
async fn reading_a_profile_answers_for_the_device_and_names_what_is_waiting_on_the_person() {
    let mut session = session(&client(profile_with_notice())).await;
    let result = session.routed(&TOOLS, json!({ "operation": "get" })).await;
    let summary = result.text();
    assert!(summary.contains("Trail slims Simulators."));
    assert!(summary.contains("ios:one is slim"));
    assert!(summary.contains("Waiting on the person: photos-library."));
}

#[tokio::test]
async fn enabling_carries_the_feature_and_a_reason() {
    let client = client(stock_profile());
    let mut session = session(&client).await;
    let arguments = json!({
        "operation": "enable",
        "feature": "photos-library",
        "reason": "the person said yes to the add-media offer",
    });
    let result = session.routed(&TOOLS, arguments).await;
    assert!(result.text().contains("photos-library is now on on ios:one."));
    assert_eq!(
        client.changes.entries(),
        [(
            TrailSimulatorProfileChange::EnableFeature {
                feature: "photos-library".into(),
                reason: "the person said yes to the add-media offer".into(),
            },
            Some(DEVICE.to_owned()),
        )]
    );
}

#[tokio::test]
async fn enabling_without_naming_a_feature_is_refused_before_anything_happens() {
    let client = client(stock_profile());
    let mut session = session(&client).await;
    assert!(session.routed(&TOOLS, json!({ "operation": "enable" })).await.is_error());
    assert_eq!(client.changes.entries(), []);
}

#[tokio::test]
async fn slimming_now_and_putting_everything_back_are_separate_explicit_operations() {
    let (changes, _) = changes(&[
        json!({ "operation": "slim_now" }),
        json!({ "operation": "restore_stock" }),
        json!({ "operation": "reset" }),
    ])
    .await;
    assert_eq!(
        changes,
        [
            TrailSimulatorProfileChange::SlimNow,
            TrailSimulatorProfileChange::RestoreStock,
            TrailSimulatorProfileChange::ResetDevice,
        ]
    );
}

#[tokio::test]
async fn clearing_apples_widgets_is_asked_for_and_only_ever_by_the_person() {
    let (changes, texts) = changes(&[
        json!({ "operation": "clear_apple_widgets" }),
        json!({ "operation": "restore_home_layout" }),
    ])
    .await;
    assert!(texts[0].contains("next boot"));
    assert_eq!(
        changes,
        [TrailSimulatorProfileChange::ClearAppleWidgets, TrailSimulatorProfileChange::RestoreHomeLayout]
    );
    assert!(tool("restore_simulator_services").description.contains("only after they say yes"));
}

#[tokio::test]
async fn reading_a_profile_names_the_apple_widgets_on_the_home_screen() {
    let mut profile = stock_profile();
    profile["homeLayout"] = json!({ "appleWidgets": 7, "canRestore": false });
    let mut session = session(&client(profile)).await;
    let result = session.routed(&TOOLS, json!({ "operation": "get" })).await;
    assert!(result.text().contains("7 Apple widget(s) on the home screen"));
}

#[tokio::test]
async fn a_measurement_reads_in_processes_and_megabytes() {
    let mut session = session(&client(stock_profile())).await;
    let result = session.routed(&TOOLS, json!({ "operation": "measure", "topCount": 3 })).await;
    assert!(result.text().contains("ios:one: 112 processes, 3072 MB."));
}

#[tokio::test]
async fn an_argument_the_operation_does_not_take_is_refused() {
    let mut session = session(&client(stock_profile())).await;
    assert!(session.routed(&TOOLS, json!({ "operation": "slim_now", "feature": "push" })).await.is_error());
}
