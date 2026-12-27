//! `get_network_traffic` and `set_network_traffic`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::{NetworkTrafficLifecycle, NetworkTrafficState};
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session, branches};

const DEVICE: &str = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const ENVIRONMENT_DEVICE: &str = "ios-simulator:environment";
const APPLICATION: &str = "com.example.app";
const TRAFFIC: &str = "traffic-mcp-lifecycle";
const TOOLS: [&str; 2] = ["get_network_traffic", "set_network_traffic"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Start { device: String, application: String, traffic: Option<String>, relaunch: bool },
    State(String),
    Stop(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn state(lifecycle: NetworkTrafficLifecycle) -> NetworkTrafficState {
    let mut wire = json!({
        "deviceId": DEVICE,
        "lifecycle": lifecycle,
        "openConnectionCount": 0,
        "reason": "Traffic stopped.",
        "metadata": metadata(),
    });
    if lifecycle != NetworkTrafficLifecycle::Off {
        let attached = json!({
            "trafficId": TRAFFIC,
            "applicationId": APPLICATION,
            "sessionId": "session-traffic",
            "generation": 7,
            "proxy": "127.0.0.1:19421",
            "mechanism": "trail-hooks",
            "caInstalled": true,
            "requiresRelaunch": false,
            "verified": true,
            "openConnectionCount": 2,
            "reason": "Proxy verified.",
        });
        for (key, value) in attached.as_object().unwrap() {
            wire[key] = value.clone();
        }
    }
    model(wire)
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        self.log.push(Invocation::Start {
            device: device_id.into(),
            application: application_id.into(),
            traffic: traffic_id.map(str::to_owned),
            relaunch,
        });
        Ok(state(NetworkTrafficLifecycle::Starting))
    }

    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.log.push(Invocation::State(device_id.into()));
        Ok(state(NetworkTrafficLifecycle::Intercepting))
    }

    async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.log.push(Invocation::Stop(device_id.into()));
        Ok(state(NetworkTrafficLifecycle::Off))
    }
}

fn started(device: &str, traffic: Option<&str>, relaunch: bool) -> Invocation {
    Invocation::Start {
        device: device.into(),
        application: APPLICATION.into(),
        traffic: traffic.map(str::to_owned),
        relaunch,
    }
}

#[tokio::test]
async fn each_network_traffic_operation_dispatches_once_and_matches_the_output_schema() {
    let cases = [
        (
            json!({ "operation": "start", "deviceId": DEVICE, "applicationId": APPLICATION, "trafficId": TRAFFIC }),
            NetworkTrafficLifecycle::Starting,
            started(DEVICE, Some(TRAFFIC), false),
        ),
        (
            json!({ "operation": "state", "deviceId": DEVICE }),
            NetworkTrafficLifecycle::Intercepting,
            Invocation::State(DEVICE.into()),
        ),
        (
            json!({ "operation": "stop", "deviceId": DEVICE }),
            NetworkTrafficLifecycle::Off,
            Invocation::Stop(DEVICE.into()),
        ),
    ];
    for (arguments, lifecycle, invocation) in cases {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), None).await;
        let result = session.routed(&TOOLS, arguments).await;
        assert_eq!(result.output()["lifecycle"], json!(lifecycle));
        assert_eq!(client.log.entries(), [invocation]);
    }
}

#[tokio::test]
async fn start_leaves_traffic_identity_to_the_daemon_and_forwards_relaunch() {
    for (arguments, relaunch) in [
        (json!({ "operation": "start", "applicationId": APPLICATION }), false),
        (json!({ "operation": "start", "applicationId": APPLICATION, "relaunch": true }), true),
    ] {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), None).await;
        session.routed(&TOOLS, arguments).await.output();
        assert_eq!(client.log.entries(), [started("@started", None, relaunch)]);
    }
}

#[tokio::test]
async fn the_environment_device_is_selected_without_a_discovery_call() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(ENVIRONMENT_DEVICE)).await;
    session.routed(&TOOLS, json!({ "operation": "state" })).await.output();
    assert_eq!(client.log.entries(), [Invocation::State(ENVIRONMENT_DEVICE.into())]);
}

#[tokio::test]
async fn rejects_unknown_operations_and_fields_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({ "operation": "status" }),
        json!({ "operation": "stop", "token": "must-not-pass" }),
        json!({ "operation": "state", "applicationId": APPLICATION }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn advertises_closed_lifecycle_variants() {
    let published = TOOLS.map(tool);
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 3);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    for one in published {
        assert_eq!(one.input_schema["$schema"], DIALECT);
        let output = one.output_schema.unwrap();
        assert_eq!(output["$schema"], DIALECT);
        assert_eq!(output["additionalProperties"], false);
        let lifecycles = json!(NetworkTrafficLifecycle::ALL);
        assert_eq!(output["properties"]["lifecycle"]["enum"], lifecycles, "{}", one.name);
    }
}
