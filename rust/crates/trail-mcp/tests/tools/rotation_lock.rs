//! `get_rotation_lock` and `set_rotation_lock`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::{DeviceRotationLockResult, DeviceRotationLockState};
use trail_mcp::client::TrailMcpClient;

use crate::daemon::tool;
use crate::more_support::{Log, Session, response_metadata};

const DEVICE: &str = "android-device:pixel";
const TOOLS: [&str; 2] = ["get_rotation_lock", "set_rotation_lock"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Read(String),
    Set(String, bool),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn result(device_id: &str, state: DeviceRotationLockState) -> DeviceRotationLockResult {
    DeviceRotationLockResult {
        device_id: device_id.into(),
        session_id: "session-rotation".into(),
        generation: 2,
        state,
        metadata: response_metadata("mcp-rotation-test"),
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        self.log.push(Invocation::Read(device_id.into()));
        let state = DeviceRotationLockState { automatic: false, changed_by_trail: true, locked_turns: Some(1) };
        Ok(result(device_id, state))
    }

    async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        self.log.push(Invocation::Set(device_id.into(), automatic));
        let state = DeviceRotationLockState {
            automatic,
            changed_by_trail: !automatic,
            locked_turns: (!automatic).then_some(0),
        };
        Ok(result(device_id, state))
    }
}

#[tokio::test]
async fn status_and_set_dispatch_once_and_share_one_output_shape_that_conforms_to_its_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;

    let status = session.routed(&TOOLS, json!({ "operation": "status" })).await;
    let auto = session.routed(&TOOLS, json!({ "operation": "set", "automatic": true })).await;
    let lock = session.routed(&TOOLS, json!({ "operation": "set", "automatic": false })).await;

    let state = &status.output()["state"];
    assert_eq!(state["automatic"], false);
    assert_eq!(state["changedByTrail"], true);
    assert_eq!(state["lockedTurns"], 1);
    assert_eq!(auto.output()["state"]["automatic"], true);
    assert!(auto.output()["state"].get("lockedTurns").is_none());
    assert!(!lock.is_error());
    assert_eq!(
        client.log.entries(),
        [
            Invocation::Read(DEVICE.into()),
            Invocation::Set(DEVICE.into(), true),
            Invocation::Set(DEVICE.into(), false),
        ]
    );
}

#[tokio::test]
async fn set_needs_automatic_and_status_takes_none() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in [
        json!({ "operation": "set" }),
        json!({ "operation": "set", "automatic": "yes" }),
        json!({ "operation": "status", "automatic": true }),
        json!({ "operation": "lock" }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn is_published_as_an_honest_read_only_info_tool_and_a_mutating_tool() {
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|one| one.name)
        .filter(|name| TOOLS.contains(&name.as_str()))
        .collect();
    assert_eq!(published, TOOLS);
    let [read, write] = TOOLS.map(tool);
    assert!(read.annotations.read_only_hint);
    assert!(!write.annotations.read_only_hint);
    assert!(!write.annotations.destructive_hint);
    // The descriptions are English: no Android UI label in another language.
    for one in [read, write] {
        assert!(!one.description.contains("Girar"), "{}", one.name);
    }
}
