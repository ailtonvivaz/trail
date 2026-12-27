//! `get_daemon_status` and `run_doctor`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{HostReadinessReport, TrailPlatformSetupSnapshot};
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{metadata, model, tool};
use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    HostReadiness,
    DaemonHealth,
}

struct Client {
    readiness: Value,
    log: Log<Invocation>,
}

fn client(readiness: Value) -> Arc<Client> {
    Arc::new(Client { readiness, log: Log::default() })
}

fn report(can_use_trail: bool, probes: Value) -> Value {
    json!({
        "canUseTrail": can_use_trail,
        "configurationRequired": false,
        "probes": probes,
        "pollExceptions": [],
        "metadata": metadata(),
    })
}

fn diagnostic(code: &str, message: &str) -> Value {
    json!({ "code": code, "message": message, "fields": [] })
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        self.log.push(Invocation::HostReadiness);
        Ok(model(self.readiness.clone()))
    }

    async fn daemon_health(&self) -> TrailClientResult<Option<api::HealthResponse>> {
        self.log.push(Invocation::DaemonHealth);
        Ok(Some(model(json!({
            "status": "ready",
            "daemonBootId": "boot-1",
            "adapters": [
                { "adapterId": "ios-simulator", "status": "ready" },
                {
                    "adapterId": "android-emulator",
                    "status": "notConfigured",
                    "diagnostic": diagnostic("android_sdk_not_found", "No SDK."),
                },
            ],
            "metadata": metadata(),
        }))))
    }

    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Err(TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "Platform setup is unavailable here."))
    }
}

#[tokio::test]
async fn reports_readiness_and_adapter_health_in_the_closed_output_schema() {
    let client = client(report(
        true,
        json!([
            { "adapterId": "ios-simulator", "platform": "ios", "status": "ready", "availableDeviceCount": 3 },
            {
                "adapterId": "android-emulator",
                "platform": "android",
                "status": "notConfigured",
                "availableDeviceCount": 0,
                "setupReason": "android_sdk_not_found",
            },
        ]),
    ));
    let mut session = Session::start(client.clone(), None).await;
    // The session holds the answer to the output schema.
    session.call("get_daemon_status", json!({})).await.output();
    assert!(tool("get_daemon_status").annotations.read_only_hint);
    assert_eq!(client.log.entries(), [Invocation::HostReadiness, Invocation::DaemonHealth]);
    session.call("get_daemon_status", json!({ "operation": "stop" })).await.refusal();
}

#[tokio::test]
async fn the_doctor_answers_the_readiness_report_at_the_root_read_only() {
    let client = client(report(
        false,
        json!([
            {
                "adapterId": "ios-simulator",
                "platform": "ios",
                "status": "blocked",
                "availableDeviceCount": 0,
                "diagnostic": diagnostic("host_platform_has_no_devices", "No usable virtual devices."),
            },
            {
                "adapterId": "android-emulator",
                "platform": "android",
                "status": "notConfigured",
                "availableDeviceCount": 0,
                "diagnostic": diagnostic("android_sdk_not_found", "No SDK."),
                "setupReason": "android_sdk_not_found",
            },
        ]),
    ));
    assert!(tool("run_doctor").annotations.read_only_hint);
    let mut session = Session::start(client.clone(), None).await;

    let result = session.call("run_doctor", json!({})).await;

    let output = result.output();
    assert_eq!(output["canUseTrail"], false);
    // Setup could not be read: the cause is in the data as well as in the text.
    assert_eq!(output["setupUnavailable"]["code"], "capability_unavailable");
    assert_eq!(output["setupUnavailable"]["message"], "Platform setup is unavailable here.");
    assert!(output.get("setup").is_none());
    assert_eq!(output["probes"].as_array().map(Vec::len), Some(2));
    assert_eq!(
        result.text(),
        concat!(
            "Trail cannot run on ",
            trail_base::this_host!(),
            "; platforms: ios blocked [host_platform_has_no_devices], android notConfigured [android_sdk_not_found]. Setup state unavailable: Platform setup is unavailable here."
        )
    );
    assert_eq!(client.log.entries(), [Invocation::HostReadiness]);
    session.call("run_doctor", json!({ "fix": true })).await.refusal();
}

#[tokio::test]
async fn a_physical_adapters_host_checks_conform_and_show_in_the_summary() {
    let adb = diagnostic("adb_server_unavailable", "The adb server is not running on port 5037.");
    let client = client(report(
        false,
        json!([{
            "adapterId": "android-device",
            "platform": "android",
            "status": "unavailable",
            "availableDeviceCount": 0,
            "diagnostic": adb,
            "toolchain": {
                "selection": "android_sdk",
                "path": "/sdk/platform-tools/adb",
                "version": "37.0.1",
                "build": "14910828",
            },
            "environment": "physical",
            "hostChecks": [{ "code": "adb_server", "status": "blocked", "diagnostic": adb }],
        }]),
    ));
    let mut session = Session::start(client, None).await;

    let result = session.call("run_doctor", json!({})).await;

    result.output();
    assert_eq!(
        result.text(),
        concat!(
            "Trail cannot run on ",
            trail_base::this_host!(),
            "; platforms: android device unavailable [adb_server_unavailable], 1 check(s) need attention. Setup state unavailable: Platform setup is unavailable here."
        )
    );
}
