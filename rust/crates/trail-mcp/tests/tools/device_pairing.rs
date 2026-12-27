//! `connect_device` and `disconnect_device`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::PhysicalDeviceConnectionResult;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

const DEVICE: &str = "android-device:TESTSERIAL01";
const ADDRESS: &str = "192.0.2.20:41555";
const CONNECT: &str = "connect_device";
const DISCONNECT: &str = "disconnect_device";

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    UseOverWifi(String),
    Connect(String),
    Disconnect(String),
    DisconnectDevice(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn connection(device_id: Option<&str>) -> PhysicalDeviceConnectionResult {
    let mut result = json!({ "metadata": metadata() });
    if let Some(id) = device_id {
        result["deviceID"] = json!(id);
    }
    model(result)
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn use_device_over_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.log.push(Invocation::UseOverWifi(device_id.into()));
        Ok(connection(Some(DEVICE)))
    }

    async fn connect_physical_device(
        &self,
        _platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.log.push(Invocation::Connect(address.into()));
        Ok(connection(Some(DEVICE)))
    }

    async fn disconnect_physical_device(
        &self,
        _platform: api::DevicePlatform,
        address: &str,
    ) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.log.push(Invocation::Disconnect(address.into()));
        Ok(connection(None))
    }

    async fn disconnect_device_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.log.push(Invocation::DisconnectDevice(device_id.into()));
        Ok(connection(Some(device_id)))
    }
}

#[tokio::test]
async fn wifi_connect_and_disconnect_dispatch_once_and_answer_the_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;

    // The session holds each answer to its tool's output schema.
    let wifi = session.call(CONNECT, json!({ "operation": "wifi_on_device" })).await;
    let connected = session.call(CONNECT, json!({ "operation": "address", "address": ADDRESS })).await;
    let disconnected = session.call(DISCONNECT, json!({ "address": "[2001:db8::1]:41555" })).await;

    assert_eq!(wifi.output()["deviceId"], DEVICE);
    connected.output();
    assert!(disconnected.output().get("deviceId").is_none());
    assert_eq!(
        client.log.entries(),
        [
            Invocation::UseOverWifi(DEVICE.into()),
            Invocation::Connect(ADDRESS.into()),
            Invocation::Disconnect("[2001:db8::1]:41555".into()),
        ]
    );
    for arguments in [
        json!({ "operation": "address" }),
        json!({ "operation": "address", "address": "" }),
        json!({ "operation": "address", "address": "a", "port": 1 }),
        json!({}),
        json!({ "operation": "scan" }),
    ] {
        assert!(session.call(CONNECT, arguments.clone()).await.is_error(), "{arguments}");
    }
    for arguments in [json!({}), json!({ "address": "" }), json!({ "address": "a", "port": 1 })] {
        assert!(session.call(DISCONNECT, arguments.clone()).await.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries().len(), 3);
}

#[tokio::test]
async fn disconnect_by_device_id_drops_every_wifi_route_of_the_device() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    let result = session.call(DISCONNECT, json!({ "deviceId": DEVICE })).await;

    assert_eq!(result.output()["deviceId"], DEVICE);
    assert_eq!(client.log.entries(), [Invocation::DisconnectDevice(DEVICE.into())]);
}

#[tokio::test]
async fn disconnect_takes_exactly_one_of_address_or_device_id() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [json!({ "address": "192.0.2.2:5555", "deviceId": DEVICE }), json!({ "deviceId": "" })] {
        assert!(session.call(DISCONNECT, arguments.clone()).await.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn every_tool_states_honest_hints() {
    let connect = tool(CONNECT);
    let disconnect = tool(DISCONNECT);
    assert!(!connect.annotations.read_only_hint);
    assert!(!disconnect.annotations.read_only_hint);
    // Only disconnecting drops a route other clients use.
    assert!(!connect.annotations.destructive_hint);
    assert!(disconnect.annotations.destructive_hint);
    // Without Wi-Fi pairing, connecting to the same address again changes nothing.
    assert!(connect.annotations.idempotent_hint);
    assert!(connect.output_schema.is_some());
    assert!(disconnect.output_schema.is_some());
}

#[tokio::test]
async fn the_pair_operation_and_the_pairing_tools_are_not_exposed() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    assert!(session.call(CONNECT, json!({ "operation": "pair", "method": "qr" })).await.is_error());
    let published: Vec<String> = trail_mcp::catalog::current().into_iter().map(|one| one.name.to_string()).collect();
    assert!(!published.iter().any(|name| name == "get_pairing" || name == "cancel_pairing"));
    assert_eq!(client.log.entries(), Vec::<Invocation>::new());
}
