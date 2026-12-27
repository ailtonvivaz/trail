//! `get_fold` and `set_fold`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session, branches, response_metadata};

const DEVICE: &str = "ios-simulator:duo-device";
const TOOLS: [&str; 2] = ["get_fold", "set_fold"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Fold(String),
    Change { device: String, target: DeviceFoldTarget, sweep_milliseconds: Option<i64> },
}

struct Client {
    state: DeviceFoldState,
    after: DeviceFoldState,
    log: Log<Invocation>,
}

fn client(state: DeviceFoldState, after: DeviceFoldState) -> Arc<Client> {
    Arc::new(Client { state, after, log: Log::default() })
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn device_fold(&self, device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        self.log.push(Invocation::Fold(device_id.into()));
        Ok(DeviceFoldResult {
            device_id: device_id.into(),
            session_id: "session-fold".into(),
            generation: 2,
            state: self.state.clone(),
            metadata: response_metadata("mcp-fold-test"),
        })
    }

    async fn change_device_fold(
        &self,
        device_id: &str,
        target: DeviceFoldTarget,
        _orientation: Option<api::DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        self.log.push(Invocation::Change { device: device_id.into(), target, sweep_milliseconds });
        Ok(DeviceFoldChangeResult {
            device_id: device_id.into(),
            session_id: "session-fold".into(),
            generation: 2,
            sequence: 7,
            before: self.state.clone(),
            after: self.after.clone(),
            duration_milliseconds: 1_500,
            metadata: response_metadata("mcp-fold-test"),
        })
    }
}

fn folded() -> DeviceFoldState {
    DeviceFoldState {
        posture: DevicePosture::Folded,
        hinge_angle_degrees: Some(0.0),
        display_identifier: 1,
        panel_count: 2,
        orientation: None,
        pose: None,
        supported_poses: DevicePose::ALL.to_vec(),
    }
}

fn unfolded(orientation: &str) -> DeviceFoldState {
    DeviceFoldState {
        posture: DevicePosture::Unfolded,
        hinge_angle_degrees: Some(130.0),
        display_identifier: 3,
        panel_count: 2,
        orientation: Some(serde_json::from_value(json!(orientation)).unwrap()),
        pose: Some(DevicePose::Book),
        supported_poses: DevicePose::ALL.to_vec(),
    }
}

#[tokio::test]
async fn status_and_set_dispatch_once_and_share_one_output_shape() {
    let client = client(folded(), unfolded("portrait"));
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;

    let status = session.routed(&TOOLS, json!({ "operation": "status" })).await;
    let arguments = json!({ "operation": "set", "posture": "unfolded", "sweepMilliseconds": 400 });
    let set = session.routed(&TOOLS, arguments).await;
    let angle = session.routed(&TOOLS, json!({ "operation": "set", "angleDegrees": 95 })).await;
    let pose = session.routed(&TOOLS, json!({ "operation": "set", "pose": "book" })).await;

    assert_eq!(status.output()["state"]["posture"], "folded");
    assert!(status.output().get("before").is_none());
    assert_eq!(set.output()["state"]["displayIdentifier"], 3);
    assert_eq!(set.output()["before"]["posture"], "folded");
    assert!(set.output().get("postureReached").is_none());
    assert!(!angle.is_error());
    assert_eq!(pose.output()["state"]["pose"], "book");
    assert_eq!(pose.output()["state"]["orientation"], "portrait");
    let change = |target, sweep_milliseconds| Invocation::Change { device: DEVICE.into(), target, sweep_milliseconds };
    assert_eq!(
        client.log.entries(),
        [
            Invocation::Fold(DEVICE.into()),
            change(DeviceFoldTarget::Posture(DevicePosture::Unfolded), Some(400)),
            change(DeviceFoldTarget::Angle(95.0), None),
            change(DeviceFoldTarget::Pose(DevicePose::Book), None),
        ]
    );
}

#[tokio::test]
async fn status_and_set_outputs_conform_to_the_closed_output_schema() {
    let state = unfolded("landscapeLeft");
    let mut session = Session::start(client(state.clone(), state), Some(DEVICE)).await;
    for arguments in [
        json!({ "operation": "status" }),
        json!({ "operation": "set", "posture": "unfolded", "orientation": "portrait", "sweepMilliseconds": 400 }),
        json!({ "operation": "set", "pose": "open", "orientation": "landscapeLeft", "sweepMilliseconds": 0 }),
        json!({ "operation": "set", "angleDegrees": 95, "orientation": "landscapeRight", "sweepMilliseconds": 800 }),
    ] {
        // `routed` holds each answer to the output schema of the tool that gave it.
        session.routed(&TOOLS, arguments).await.output();
    }
}

#[tokio::test]
async fn set_takes_exactly_one_target_and_status_takes_no_target() {
    let client = client(folded(), folded());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in [
        json!({ "operation": "set" }),
        json!({ "operation": "set", "posture": "folded", "angleDegrees": 10 }),
        json!({ "operation": "status", "posture": "folded" }),
        json!({ "operation": "set", "posture": "tent" }),
        json!({ "operation": "set", "pose": "folded" }),
        json!({ "operation": "set", "pose": "book", "posture": "unfolded" }),
        json!({ "operation": "set", "pose": "openWide" }),
        json!({ "operation": "set", "pose": "openTall" }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn advertises_four_closed_variants() {
    let found: Vec<Value> = TOOLS.iter().flat_map(|name| branches(&tool(name).input_schema)).collect();
    assert_eq!(found.len(), 4);
    // Every set variant holds the device in an orientation, as the API and the CLI do.
    for branch in &found[1..] {
        assert!(branch["properties"].get("orientation").is_some());
    }
    let pose = found.iter().find(|branch| branch["properties"].get("pose").is_some()).unwrap();
    assert_eq!(pose["properties"]["pose"]["enum"], json!(["closed", "tent", "laptop", "book", "open"]));
}
