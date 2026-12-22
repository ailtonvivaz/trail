//! A client with no daemon behind it: only what the server itself reads answers.

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client::installation::Notice;
use trail_client_models::{DeviceList, TrailToolsetSettings};
use trail_mcp::client::TrailMcpClient;

pub struct FakeClient {
    pub toolsets: TrailClientResult<TrailToolsetSettings>,
    pub devices: DeviceList,
    pub notice: Mutex<Option<Notice>>,
}

impl Default for FakeClient {
    fn default() -> Self {
        Self { toolsets: Ok(TrailToolsetSettings::new([])), devices: devices(json!([])), notice: Mutex::new(None) }
    }
}

/// The device list of `devices`, each a descriptor as the client prints it.
pub fn devices(devices: Value) -> DeviceList {
    serde_json::from_value(json!({
        "devices": devices,
        "diagnostics": [],
        "notConfigured": [],
        "configurationRequired": false,
        "metadata": metadata(),
    }))
    .expect("a device list")
}

/// The metadata of an answer of the daemon.
pub fn metadata() -> Value {
    json!({ "protocolVersion": { "major": 0, "minor": 5 }, "correlationId": "correlation" })
}

#[async_trait]
impl TrailMcpClient for FakeClient {
    fn take_daemon_notice(&self) -> Option<Notice> {
        self.notice.lock().unwrap().take()
    }

    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        self.toolsets.clone()
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Ok(self.devices.clone())
    }
}
