//! `get_react_native` and `connect_react_native`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::daemon::{metadata, model};
use crate::more_support::{Log, Session};

const DEVICE: &str = "ios:sample";
const APPLICATION: &str = "com.example.app";
const TOOLS: [&str; 2] = ["get_react_native", "connect_react_native"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Status(String, String),
    Reconnect(String, String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn connected(device_id: &str, application_id: &str) -> ReactNativeStatus {
    model(json!({
        "deviceId": device_id,
        "applicationId": application_id,
        "state": "connected",
        "metro": "127.0.0.1:8081",
        "target": {
            "id": "4a97-1",
            "deviceName": "iPhone 17 Pro",
            "capabilities": { "supportsMultipleDebuggers": true, "nativePageReloads": true },
            "reactNativeVersion": "0.86.0",
        },
        "metadata": metadata(),
    }))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn react_native_status(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.log.push(Invocation::Status(device_id.into(), application_id.into()));
        Ok(connected(device_id, application_id))
    }

    async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.log.push(Invocation::Reconnect(device_id.into(), application_id.into()));
        Ok(connected(device_id, application_id))
    }

    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Ok(model(json!({
            "deviceId": device_id,
            "lifecycle": "intercepting",
            "trafficId": "t",
            "applicationId": APPLICATION,
            "sessionId": "s",
            "generation": 1,
            "mechanism": "react-native-inspector",
            "requiresRelaunch": false,
            "verified": true,
            "openConnectionCount": 0,
            "reason": "react-native-inspector-reconnecting",
            "source": "javascript",
            "inspector": { "endpoint": "127.0.0.1:8081", "targetId": "4a97-1", "reactNativeVersion": "0.86.0" },
            "metadata": metadata(),
        })))
    }
}

#[tokio::test]
async fn connect_reconnects_once_and_answers_the_status_in_the_closed_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "connect", "deviceId": DEVICE, "applicationId": APPLICATION });
    let result = session.routed(&TOOLS, arguments).await;
    assert!(!result.is_error(), "{}", result.text());
    assert_eq!(client.log.entries(), [Invocation::Reconnect(DEVICE.into(), APPLICATION.into())]);
}

#[tokio::test]
async fn status_dispatches_once_and_its_output_fits_the_closed_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "status", "deviceId": DEVICE, "applicationId": APPLICATION });
    let result = session.routed(&TOOLS, arguments).await;
    assert_eq!(result.output()["state"], "connected");
    assert_eq!(client.log.entries(), [Invocation::Status(DEVICE.into(), APPLICATION.into())]);
}

#[tokio::test]
async fn rejects_unknown_fields_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "status", "applicationId": "a", "eval": "1" });
    assert!(session.routed(&TOOLS, arguments).await.is_error());
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn a_javascript_traffic_reports_its_source_and_inspector_inside_the_closed_traffic_schema() {
    let mut session = Session::start(Arc::new(Client::default()), None).await;
    let arguments = json!({ "operation": "state", "deviceId": DEVICE });
    let result = session.routed(&["get_network_traffic", "set_network_traffic"], arguments).await;
    assert_eq!(result.output()["source"], "javascript");
}
