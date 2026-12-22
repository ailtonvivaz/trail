//! `trail network traffic`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{NetworkTrafficLifecycle, NetworkTrafficState, ResponseMetadata, TrailProtocolVersion};

struct Fake {
    harness: Harness,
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
    async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        let relaunch = if relaunch { ":relaunch" } else { "" };
        self.harness.record(format!(
            "start:{device_id}:{application_id}:{}{relaunch}",
            traffic_id.unwrap_or("generated")
        ));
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
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment") };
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
    assert_eq!(fake.harness.calls(), ["start:ios:explicit:com.example.Sample:traffic-explicit"]);
    let output = fake.harness.output();
    assert!(output.contains("traffic-explicit is intercepting"), "{output}");
}

#[tokio::test]
async fn start_relaunch_asks_for_the_relaunch_with_the_start() {
    let fake = Fake { harness: Harness::new() };
    let arguments = [
        "network", "traffic", "start", "--device", "ios:explicit", "--app", "com.example.Sample", "--relaunch",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["start:ios:explicit:com.example.Sample:generated:relaunch"]);
}

#[tokio::test]
async fn status_uses_trail_device_and_emits_a_camel_case_json_state() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment") };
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
    let fake = Fake { harness };
    assert_eq!(run(&fake, &["network", "traffic", "stop"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["stop:@started"]);
    assert_eq!(fake.harness.output(), "Network traffic is off for @started.\n");
    assert_eq!(fake.harness.errors(), "");
}
