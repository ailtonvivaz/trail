//! `trail network traffic`.

use crate::support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    NetworkTrafficLifecycle, NetworkTrafficState, ResponseMetadata, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityReport, ToolCapabilityStatus, ToolOperationAvailability, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    capabilities: Option<ToolCapabilityReport>,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn state(device_id: &str, lifecycle: NetworkTrafficLifecycle, traffic_id: &str) -> NetworkTrafficState {
    let on = lifecycle != NetworkTrafficLifecycle::Off;
    let text = |value: &str| on.then(|| value.to_owned());
    NetworkTrafficState {
        device_id: device_id.to_owned(),
        lifecycle,
        traffic_id: text(traffic_id),
        application_id: text("com.example.Sample"),
        session_id: text("session-cli"),
        generation: on.then_some(2),
        proxy: text("127.0.0.1:19421"),
        mechanism: text("trail-hooks"),
        ca_installed: on.then_some(true),
        requires_relaunch: on.then_some(false),
        verified: on.then_some(true),
        open_connection_count: if on { 2 } else { 0 },
        reason: None,
        source: None,
        inspector: None,
        metadata: ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "corr-traffic-cli".to_owned(),
        },
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        self.harness.record(format!("capabilities:{device_id}"));
        self.capabilities
            .clone()
            .ok_or_else(|| TrailClientError::new(TrailClientErrorCode::DeviceNotFound, "No such device."))
    }

    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        let relaunch = if relaunch { ":relaunch" } else { "" };
        self.harness
            .record(format!("start:{device_id}:{application_id}:{}{relaunch}", traffic_id.unwrap_or("generated")));
        let traffic_id = traffic_id.unwrap_or("generated-traffic");
        Ok(state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id))
    }

    async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.harness.record(format!("status:{device_id}"));
        Ok(state(device_id, NetworkTrafficLifecycle::Intercepting, "traffic-cli"))
    }

    async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.harness.record(format!("stop:{device_id}"));
        Ok(state(device_id, NetworkTrafficLifecycle::Off, "traffic-cli"))
    }
}

#[tokio::test]
async fn start_gives_the_device_option_precedence_and_forwards_app_and_traffic() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment"), ..Fake::default() };
    let arguments = [
        "network",
        "traffic",
        "start",
        "--device",
        "ios:explicit",
        "--app",
        "com.example.Sample",
        "--traffic",
        "traffic-explicit",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.calls(),
        ["capabilities:ios:explicit", "start:ios:explicit:com.example.Sample:traffic-explicit"]
    );
    assert_eq!(fake.harness.errors(), "");
    let output = fake.harness.output();
    assert!(output.contains("traffic-explicit is intercepting"), "{output}");
}

#[tokio::test]
async fn start_relaunch_asks_for_the_relaunch_with_the_start() {
    let fake = Fake { harness: Harness::new(), ..Fake::default() };
    let arguments =
        ["network", "traffic", "start", "--device", "ios:explicit", "--app", "com.example.Sample", "--relaunch"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.calls(),
        ["capabilities:ios:explicit", "start:ios:explicit:com.example.Sample:generated:relaunch"]
    );
}

#[tokio::test]
async fn status_uses_trail_device_and_emits_a_camel_case_json_state() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment"), ..Fake::default() };
    let arguments = ["network", "traffic", "status", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["status:ios:environment"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "network.traffic.status");
    assert_eq!(envelope["data"]["deviceId"], "ios:environment");
    assert_eq!(envelope["data"]["trafficId"], "traffic-cli");
    assert_eq!(envelope["data"]["applicationId"], "com.example.Sample");
    assert_eq!(envelope["data"]["openConnectionCount"], 2);
}

#[tokio::test]
async fn stop_forwards_the_daemon_resolved_started_selector() {
    let mut harness = Harness::new();
    harness.client_instance_id = Mutex::new(None);
    let fake = Fake { harness, ..Fake::default() };
    assert_eq!(run(&fake, &["network", "traffic", "stop"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["stop:@started"]);
    assert_eq!(fake.harness.output(), "Network traffic is off for @started.\n");
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn start_says_what_ios_may_record_before_it_starts_and_only_on_an_iphone_that_can() {
    let report = |device: &str, status| ToolCapabilityReport {
        provider_id: "device-tools".to_owned(),
        device_id: device.to_owned(),
        session_id: "session-cli".to_owned(),
        generation: 1,
        capabilities: vec![ToolCapabilityAvailability {
            capability_id: ToolCapabilityId::Network,
            status,
            operations: vec![ToolOperationAvailability {
                operation_id: "inspect".to_owned(),
                status,
                diagnostic: None,
            }],
            diagnostic: None,
        }],
        metadata: ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "corr-capabilities-cli".to_owned(),
        },
    };
    for (device, status, warns) in [
        ("ios-device:sample", ToolCapabilityStatus::Ready, true),
        ("ios-device:sample", ToolCapabilityStatus::Unavailable, false),
        ("android-device:sample", ToolCapabilityStatus::Ready, false),
    ] {
        let fake = Fake { harness: Harness::new(), capabilities: Some(report(device, status)) };
        let arguments = ["network", "traffic", "start", "--device", "phone", "--app", "com.example.Sample", "--json"];
        assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
        assert_eq!(fake.harness.errors().contains("requests of other apps"), warns, "{device} {status:?}");
        // The text goes beside the result, which stays one JSON envelope.
        assert_eq!(fake.harness.json()["status"], "success");
    }
}
