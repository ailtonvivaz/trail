//! `get_device_preferences` and `set_device_preferences`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::PhysicalDevicePreferences;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::tool;
use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Read,
    Set(PhysicalDevicePreferences),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        self.log.push(Invocation::Read);
        Ok(PhysicalDevicePreferences { turn_on_wireless_when_plugged: false })
    }

    async fn set_physical_device_preferences(
        &self,
        preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        self.log.push(Invocation::Set(preferences));
        Ok(preferences)
    }
}

#[test]
fn the_read_tool_is_read_only_and_the_write_tool_changes_idempotently_without_deleting() {
    assert!(tool("get_device_preferences").annotations.read_only_hint);
    let write = tool("set_device_preferences").annotations;
    assert!(!write.read_only_hint);
    assert!(!write.destructive_hint);
    assert!(write.idempotent_hint);
}

#[tokio::test]
async fn info_reads_the_setting_and_set_writes_it_and_returns_it_as_it_is_now() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    let read = session.call("get_device_preferences", json!({})).await;
    assert_eq!(read.output()["turnOnWirelessWhenPlugged"], false);

    let written = session.call("set_device_preferences", json!({ "turnOnWirelessWhenPlugged": true })).await;
    assert_eq!(written.output()["turnOnWirelessWhenPlugged"], true);
    assert_eq!(
        client.log.entries(),
        [Invocation::Read, Invocation::Set(PhysicalDevicePreferences { turn_on_wireless_when_plugged: true })]
    );
}

#[tokio::test]
async fn set_needs_the_boolean_and_takes_nothing_else() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [json!({}), json!({ "turnOnWirelessWhenPlugged": true, "deviceId": "x" })] {
        let result = session.call("set_device_preferences", arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}
