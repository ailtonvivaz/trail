//! `get_device_control` and `release_device_control`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::{TrailToolset, catalog, confirmation, human_input};

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

const DEVICE: &str = "ios-simulator:SIM-1";

#[derive(Default)]
struct Client {
    released: Log<String>,
}

fn driver(kind: &str, instance_id: &str, name: &str, active: bool, since: u64) -> Value {
    json!({
        "client": { "kind": kind, "instanceId": instance_id, "name": name },
        "active": active,
        "sinceMonotonicNanoseconds": since,
    })
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn device_control(&self, device_id: &str) -> TrailClientResult<api::DeviceControlResponse> {
        Ok(model(json!({
            "deviceId": device_id,
            "controller": driver("mcp", "mcp-claude", "Claude Code", true, 9),
            "metadata": metadata(),
        })))
    }

    async fn release_device_control(&self, device_id: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        self.released.push(device_id.into());
        Ok(model(json!({
            "deviceId": device_id,
            "released": true,
            "previousController": driver("cli", "cli-codex", "Codex", false, 4),
            "metadata": metadata(),
        })))
    }
}

#[tokio::test]
async fn get_device_control_is_read_only_and_reports_free_or_controlled_state() {
    let published = tool("get_device_control");
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);

    let mut session = Session::start(Arc::new(Client::default()), Some(DEVICE)).await;
    let result = session.call("get_device_control", json!({})).await;
    assert_eq!(result.output()["deviceId"], DEVICE);
    assert_eq!(result.output()["controller"]["active"], true);
}

#[tokio::test]
async fn release_device_control_is_interrupting_reversible_confirmed_and_clears_control() {
    let published = tool("release_device_control");
    assert!(!published.annotations.read_only_hint);
    assert!(published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(confirmation::CONFIRMED_TOOLS.contains(&"release_device_control"));
    assert!(confirmation::REVERSIBLE_CONFIRMED_TOOLS.contains(&"release_device_control"));

    let Value::Object(arguments) = json!({ "deviceId": DEVICE }) else { unreachable!() };
    let summary = human_input::summary(&published, &arguments, "the shared domains");
    assert!(summary.contains(DEVICE), "{summary}");
    assert!(!summary.contains("cannot be undone"), "{summary}");

    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    let arguments = json!({ "deviceId": "ios-simulator:SIM-2", "confirm": true });
    let result = session.call("release_device_control", arguments).await;
    assert_eq!(result.output()["released"], true);
    assert_eq!(client.released.entries(), ["ios-simulator:SIM-2"]);
}

#[test]
fn device_control_tools_live_in_the_device_toolset_and_stay_out_of_basic_and_always_load() {
    for name in ["get_device_control", "release_device_control"] {
        assert!(TrailToolset::Device.tool_names().contains(&name), "{name}");
        assert!(!TrailToolset::Basic.tool_names().contains(&name), "{name}");
        assert!(!catalog::ALWAYS_LOAD_TOOL_NAMES.contains(&name), "{name}");
    }
}
