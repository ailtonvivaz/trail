//! `trail network configure`, `clear` and `probe`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationResult, NetworkProxyProbeResult,
    ResponseMetadata, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    configured: Mutex<Option<(String, NetworkProxyConfiguration)>>,
    probed: Mutex<Option<(String, String, String)>>,
    inactive_reason: Option<String>,
}

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-network".to_owned() }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        self.harness.record(format!("configure:{device_id}"));
        let result = NetworkProxyConfigurationResult {
            device_id: device_id.to_owned(),
            session_id: "session-network".to_owned(),
            generation: 1,
            proxy: format!("{}:{}", configuration.host, configuration.port),
            mechanism: "trail-hooks".to_owned(),
            ca_installed: configuration.ca_certificate_path.is_some(),
            requires_relaunch: true,
            metadata: metadata(),
        };
        *locked(&self.configured) = Some((device_id.to_owned(), configuration));
        Ok(result)
    }

    async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        self.harness.record(format!("clear:{device_id}"));
        Ok(NetworkProxyClearResult {
            device_id: device_id.to_owned(),
            session_id: "session-network".to_owned(),
            generation: 2,
            cleared: true,
            metadata: metadata(),
        })
    }

    async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        self.harness.record(format!("probe:{device_id}"));
        *locked(&self.probed) = Some((device_id.to_owned(), traffic_id.to_owned(), application_id.to_owned()));
        let verified = self.inactive_reason.is_none();
        Ok(NetworkProxyProbeResult {
            device_id: device_id.to_owned(),
            session_id: "session-network".to_owned(),
            generation: 3,
            verified,
            traffic_id: verified.then(|| traffic_id.to_owned()),
            process_id: verified.then_some(4_242),
            reason: self.inactive_reason.clone(),
            metadata: metadata(),
        })
    }
}

#[tokio::test]
async fn configure_gives_the_device_option_precedence_and_emits_the_human_result() {
    let fake =
        Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment"), ..Fake::default() };
    let arguments = [
        "network",
        "configure",
        "--device",
        "ios:explicit",
        "--host",
        "10.0.2.2",
        "--port",
        "8888",
        "--ca-cert",
        "/tmp/trail-ca.pem",
        "--traffic",
        "traffic-01",
        "--app",
        "com.example.Sample",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());

    assert_eq!(fake.harness.calls(), ["configure:ios:explicit"]);
    let (device_id, configuration) = locked(&fake.configured).clone().unwrap();
    assert_eq!(device_id, "ios:explicit");
    assert_eq!(configuration.host, "10.0.2.2");
    assert_eq!(configuration.port, 8_888);
    assert_eq!(configuration.ca_certificate_path.as_deref(), Some("/tmp/trail-ca.pem"));
    assert_eq!(configuration.traffic_id, "traffic-01");
    assert_eq!(configuration.application_id, "com.example.Sample");
    assert_eq!(
        fake.harness.output(),
        "Network proxy 10.0.2.2:8888 configured via trail-hooks. Relaunch the application to activate it.\n"
    );
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn clear_uses_trail_device_and_emits_the_stable_json_envelope() {
    let fake =
        Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:environment"), ..Fake::default() };
    assert_eq!(run(&fake, &["network", "clear", "--json"]).await, 0, "{}", fake.harness.errors());

    assert_eq!(fake.harness.calls(), ["clear:ios:environment"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["schemaVersion"], 1);
    assert_eq!(envelope["command"], "network.clear");
    assert_eq!(envelope["status"], "success");
    assert_eq!(envelope["data"]["deviceId"], "ios:environment");
    assert_eq!(envelope["data"]["sessionId"], "session-network");
    assert_eq!(envelope["data"]["generation"], 2);
    assert_eq!(envelope["data"]["cleared"], true);
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn probe_forwards_the_started_selector_and_explains_an_inactive_hook() {
    let mut harness = Harness::new();
    harness.client_instance_id = Mutex::new(None);
    let fake = Fake { harness, inactive_reason: Some("hook handshake missing".to_owned()), ..Fake::default() };
    let arguments = ["network", "probe", "--traffic", "traffic-01", "--app", "com.example.Sample"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());

    assert_eq!(fake.harness.calls(), ["probe:@started"]);
    assert_eq!(
        locked(&fake.probed).clone().unwrap(),
        ("@started".to_owned(), "traffic-01".to_owned(), "com.example.Sample".to_owned())
    );
    assert_eq!(fake.harness.output(), "Network hooks are inactive for @started (hook handshake missing).\n");
    assert_eq!(fake.harness.errors(), "");
}
