//! `trail devices control`, and the command line of `trail devices frame`.

#[macro_use]
mod support;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, parsed, run};
use trail_api as api;
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::TrailProtocolVersion;

const DEVICE: &str = "ios-simulator:SIM-1";

struct Fake {
    harness: Harness,
    controller: Option<Value>,
}

impl Fake {
    fn new(controller: Option<(&str, &str, &str, bool, u64)>) -> Self {
        let controller = controller.map(|(kind, instance, name, active, since)| {
            json!({
                "client": {"kind": kind, "instanceId": instance, "name": name},
                "active": active,
                "sinceMonotonicNanoseconds": since,
            })
        });
        Self { harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE), controller }
    }

    fn answer(&self, mut body: Value, controller_key: &str) -> Value {
        body["deviceId"] = json!(DEVICE);
        body["metadata"] = json!({"protocolVersion": TrailProtocolVersion::CURRENT, "correlationId": "corr-ctrl-cli"});
        if let Some(controller) = &self.controller {
            body[controller_key] = controller.clone();
        }
        body
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn device_control(&self, device: &str) -> TrailClientResult<api::DeviceControlResponse> {
        self.harness.record(format!("get:{device}"));
        Ok(serde_json::from_value(self.answer(json!({}), "controller")).unwrap())
    }

    async fn release_device_control(&self, device: &str) -> TrailClientResult<api::DeviceControlReleaseResponse> {
        self.harness.record(format!("release:{device}"));
        let body = json!({"released": self.controller.is_some()});
        Ok(serde_json::from_value(self.answer(body, "previousController")).unwrap())
    }
}

#[tokio::test]
async fn devices_control_defaults_to_get_and_reports_control_in_human_and_json_forms() {
    let fake = Fake::new(Some(("mcp", "mcp-claude", "Claude Code", true, 7)));
    assert_eq!(run(&fake, &["devices", "control"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(run(&fake, &["devices", "control", "get", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), [format!("get:{DEVICE}"), format!("get:{DEVICE}")]);
    let output = fake.harness.output();
    for expected in [
        "ios-simulator:SIM-1 is controlled by \"Claude Code\" (mcp).",
        "\"command\":\"devices.control.get\"",
        "\"instanceId\":\"mcp-claude\"",
    ] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn devices_control_release_needs_confirm_only_when_the_device_is_held() {
    let held = Fake::new(Some(("cli", "cli-codex", "Codex", false, 12)));
    assert_ne!(run(&held, &["devices", "control", "release", "--json"]).await, 0);
    let denied = held.harness.output();
    assert!(denied.contains("confirmation_required") && denied.contains("Codex"), "{denied}");
    assert_eq!(held.harness.calls(), [format!("get:{DEVICE}")]);

    assert_eq!(run(&held, &["devices", "control", "release", "--confirm", "--json"]).await, 0);
    assert_eq!(held.harness.calls(), [format!("get:{DEVICE}"), format!("release:{DEVICE}")]);
    let output = held.harness.output();
    assert!(output.contains("\"command\":\"devices.control.release\""), "{output}");
    assert!(output.contains("\"released\":true"), "{output}");

    // Already free: no --confirm needed.
    let free = Fake::new(None);
    assert_eq!(run(&free, &["devices", "control", "release"]).await, 0, "{}", free.harness.errors());
    assert_eq!(free.harness.calls(), [format!("get:{DEVICE}"), format!("release:{DEVICE}")]);
    assert!(free.harness.output().contains("ios-simulator:SIM-1 was already free."));
}

#[test]
fn frame_has_diagnose_by_default_and_repair_which_writes_only_with_apply() {
    let line = |arguments: &[&str]| parsed(arguments).unwrap_or_else(|exit| panic!("{}", exit.stderr));
    assert!(line(&["devices", "frame"]).starts_with("DeviceFrameDiagnoseCommand {"));
    let planned = line(&["devices", "frame", "repair", "--device", "a"]);
    assert!(planned.starts_with("DeviceFrameRepairCommand {") && planned.contains("apply: false"), "{planned}");
    let applied = line(&["devices", "frame", "repair", "--apply", "--json"]);
    assert!(applied.contains("apply: true") && applied.contains("json: true"), "{applied}");
}
