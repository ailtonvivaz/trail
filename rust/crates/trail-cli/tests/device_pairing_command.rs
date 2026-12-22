//! `trail devices wifi`, `connect` and `disconnect`, and the `devicePairings` topic.

#[macro_use]
mod support;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use trail_api as api;
use trail_cli::environment::{DaemonEnvironment, DevicePairingEnvironment, Events, ObservationEnvironment};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult, TrailObserved};
use trail_client_models::{PhysicalDeviceConnectionResult, ResponseMetadata, TrailErrorDetail, TrailProtocolVersion};

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-pairing".to_owned() }
}

fn connection(device_id: Option<&str>) -> PhysicalDeviceConnectionResult {
    PhysicalDeviceConnectionResult { device_id: device_id.map(str::to_owned), metadata: metadata() }
}

struct PairingBackend {
    harness: Harness,
    wifi_failure: Option<TrailClientError>,
    /// The attempts each change of the `devicePairings` topic carries.
    changes: Vec<Vec<Value>>,
}

impl PairingBackend {
    fn new() -> Self {
        Self { harness: Harness::new(), wifi_failure: None, changes: Vec::new() }
    }
}

impl DaemonEnvironment for PairingBackend {}

#[async_trait]
impl DevicePairingEnvironment for PairingBackend {
    async fn connect(&self, address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.harness.record(format!("connect:{address}"));
        Ok(connection(Some("android-device:MOTO")))
    }

    async fn disconnect(&self, address: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.harness.record(format!("disconnect:{address}"));
        Ok(connection(None))
    }

    async fn disconnect_device(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.harness.record(format!("disconnect-device:{device_id}"));
        Ok(connection(Some(device_id)))
    }

    async fn use_over_wifi(&self, device_id: &str) -> TrailClientResult<PhysicalDeviceConnectionResult> {
        self.harness.record(format!("wifi:{device_id}"));
        match &self.wifi_failure {
            Some(failure) => Err(failure.clone()),
            None => Ok(connection(Some(device_id))),
        }
    }
}

impl ObservationEnvironment for PairingBackend {
    fn device_pairings(&self) -> Events<TrailObserved<api::PhysicalDevicePairingsResponse>> {
        self.harness.record("observe");
        let values: Vec<_> = self
            .changes
            .iter()
            .zip(1u64..)
            .map(|(pairings, revision)| {
                let value = serde_json::from_value(json!({
                    "pairings": pairings,
                    "metadata": {"protocolVersion": TrailProtocolVersion::CURRENT, "correlationId": "corr-pairing"},
                }))
                .unwrap();
                Ok(TrailObserved::Value { value, revision })
            })
            .collect();
        Box::pin(futures_util::stream::iter(values))
    }
}

command_environment!(PairingBackend);
unused_families!(PairingBackend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ScreenReaderEnvironment, RegionalEnvironment,
    ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn pairing(state: &str) -> Value {
    json!({
        "id": "pairing-1",
        "platform": "android",
        "method": "qr",
        "state": state,
        "startedAtMilliseconds": 1_800_000_000_000_i64,
        "expiresAtMilliseconds": 1_800_000_120_000_i64,
    })
}

#[test]
fn pair_and_pairing_are_not_registered_while_the_feature_switch_is_off() {
    assert!(!trail_mcp::toolsets::ANDROID_WIRELESS_PAIRING);
    for name in ["pair", "pairing"] {
        assert!(parsed(&["devices", name]).is_err(), "devices {name} must not be a command");
    }
}

#[tokio::test]
async fn wifi_connect_and_disconnect_call_the_daemon_once_and_print_the_device() {
    let backend = PairingBackend::new();
    assert_eq!(run(&backend, &["devices", "wifi", "android-device:MOTO"]).await, 0);
    assert_eq!(run(&backend, &["devices", "connect", "192.0.2.20:41555", "--json"]).await, 0);
    assert_eq!(run(&backend, &["devices", "disconnect", "[fe80::1]:41555"]).await, 0);

    assert_eq!(
        backend.harness.calls(),
        ["wifi:android-device:MOTO", "connect:192.0.2.20:41555", "disconnect:[fe80::1]:41555"]
    );
    let output = backend.harness.output();
    assert!(output.contains("android-device:MOTO is set up for Wi-Fi"));
    assert!(output.contains("\"command\":\"devices.connect\""));
    assert!(output.contains("Wi-Fi route [fe80::1]:41555 dropped."));
}

#[tokio::test]
async fn disconnect_takes_exactly_one_of_the_address_or_device() {
    for arguments in [
        &["devices", "disconnect"][..],
        &["devices", "disconnect", "192.0.2.2:5555", "--device", "android-device:MOTO"][..],
    ] {
        let backend = PairingBackend::new();
        assert_eq!(run(&backend, arguments).await, 64, "{arguments:?}");
        assert_eq!(backend.harness.calls(), Vec::<String>::new());
    }
}

#[tokio::test]
async fn disconnect_device_drops_every_wifi_route_of_the_device() {
    let backend = PairingBackend::new();
    assert_eq!(run(&backend, &["devices", "disconnect", "--device", "android-device:MOTO"]).await, 0);

    assert_eq!(backend.harness.calls(), ["disconnect-device:android-device:MOTO"]);
    assert!(backend.harness.output().contains("Wi-Fi of android-device:MOTO disconnected."));
}

#[tokio::test]
async fn a_wifi_failure_prints_the_guidance_for_its_diagnostic() {
    let mut backend = PairingBackend::new();
    backend.wifi_failure = Some(
        TrailClientError::new(TrailClientErrorCode::HostTransportUnavailable, "No route to host.")
            .with_details(vec![TrailErrorDetail::new("diagnostic", "adb_local_network_denied")]),
    );
    assert_eq!(run(&backend, &["devices", "wifi", "android-device:MOTO"]).await, 1);

    let errors = backend.harness.errors();
    assert!(errors.contains("Local Network"), "{errors}");
    assert!(errors.contains("adb kill-server"), "{errors}");
}

#[tokio::test]
async fn observe_device_pairings_prints_one_line_per_change_without_any_secret() {
    let mut expired = pairing("failed");
    expired["diagnostic"] = json!({"code": "pairing_expired", "message": "Expired.", "fields": []});
    let mut backend = PairingBackend::new();
    backend.changes = vec![vec![pairing("waitingForScan")], vec![expired]];

    assert_eq!(run(&backend, &["observe", "devicePairings"]).await, 0);

    assert_eq!(
        backend.harness.output(),
        "devicePairings rev=1 count=1: pairing-1 qr waitingForScan\n\
         devicePairings rev=2 count=1: pairing-1 qr failed [pairing_expired]\n"
    );

    locked(&backend.harness.stdout).clear();
    let refused = ["observe", "devicePairings", "--device", "android:one", "--json"];
    assert_eq!(run(&backend, &refused).await, 1);
    assert!(backend.harness.output().contains("invalid_argument"));
}
