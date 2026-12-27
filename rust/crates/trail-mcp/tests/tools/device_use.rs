//! `use_device`, `release_device` and `take_over_device`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

const DEVICE: &str = "ios-device:0001";
const TOOLS: [&str; 3] = ["use_device", "release_device", "take_over_device"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Use(String),
    Release(String),
    TakeOver(String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn use_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReceipt> {
        self.log.push(Invocation::Use(device_id.into()));
        Ok(model(json!({
            "deviceID": device_id,
            "usage": { "state": "inUse", "requested": true, "activeOperations": 0, "clients": [] },
            "metadata": metadata(),
        })))
    }

    async fn release_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        self.log.push(Invocation::Release(device_id.into()));
        Ok(model(json!({ "deviceID": device_id, "released": true, "metadata": metadata() })))
    }

    async fn take_over_device(&self, device_id: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        self.log.push(Invocation::TakeOver(device_id.into()));
        Ok(model(json!({
            "deviceID": device_id,
            "previousHolder": { "processID": 42, "dataHome": "/tmp/other-trail", "sinceMilliseconds": 1 },
            "metadata": metadata(),
        })))
    }
}

#[test]
fn release_device_and_take_over_device_are_destructive_and_use_device_is_not() {
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|one| one.name)
        .filter(|name| TOOLS.contains(&name.as_str()))
        .collect();
    assert_eq!(published, TOOLS);
    let [used, release, take_over] = TOOLS.map(tool);
    assert!(!used.annotations.read_only_hint);
    assert!(!used.annotations.destructive_hint);
    assert!(release.annotations.destructive_hint);
    assert!(release.annotations.idempotent_hint);
    assert!(release.description.contains("interrupts"), "{}", release.description);
    assert!(take_over.annotations.destructive_hint);
    assert!(!take_over.annotations.idempotent_hint);
}

#[tokio::test]
async fn take_over_asks_the_other_trail_to_let_the_device_go_and_names_who_had_it() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "take_over", "deviceId": DEVICE, "confirm": true });
    let result = session.routed(&TOOLS, arguments).await;
    assert_eq!(result.output()["previousHolder"]["dataHome"], "/tmp/other-trail");
    assert_eq!(client.log.entries(), [Invocation::TakeOver(DEVICE.into())]);
}

#[tokio::test]
async fn use_asks_the_client_to_use_the_device_and_returns_its_usage() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let result = session.routed(&TOOLS, json!({ "operation": "use", "deviceId": DEVICE })).await;
    assert_eq!(result.output()["usage"]["state"], "inUse");
    assert_eq!(client.log.entries(), [Invocation::Use(DEVICE.into())]);
}

#[tokio::test]
async fn release_stops_using_the_device_and_says_whether_anything_was_released() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let arguments = json!({ "operation": "release", "deviceId": DEVICE, "confirm": true });
    let result = session.routed(&TOOLS, arguments).await;
    assert_eq!(result.output()["released"], true);
    assert_eq!(client.log.entries(), [Invocation::Release(DEVICE.into())]);
}

#[tokio::test]
async fn a_missing_device_or_an_unknown_operation_is_refused_before_any_client_call() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [json!({ "operation": "use" }), json!({ "operation": "toggle", "deviceId": DEVICE })] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}
