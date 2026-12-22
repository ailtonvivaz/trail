//! `trail devices start`, `stop`, `restart` and `model`.

#[macro_use]
mod support;

use std::path::PathBuf;
use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    DeviceDescriptor, DeviceEnvironment, DeviceModelDescriptor, DeviceModelFormat, DeviceModelKind,
    DeviceObservedState, DevicePlatform, DeviceRestartReceipt, DeviceStartReceipt, DeviceStopReceipt, ResponseMetadata,
    SessionReadiness, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    staging: Mutex<PathBuf>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), ..Self::default() }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "lifecycle".to_owned() }
}

fn device(state: DeviceObservedState) -> DeviceDescriptor {
    DeviceDescriptor {
        device_id: "ios-simulator:7639d677-0000-4000-8000-000000000001".to_owned(),
        reference: "7639d677".to_owned(),
        platform: DevicePlatform::Ios,
        environment: DeviceEnvironment::Simulator,
        name: "iPhone 17 Pro".to_owned(),
        runtime: "iOS 27.2".to_owned(),
        hardware_model: None,
        model_name: None,
        manufacturer: None,
        observed_state: state,
        boot_identity: (state == DeviceObservedState::Started).then(|| "boot".to_owned()),
        session_readiness: SessionReadiness::NotProbed,
        diagnostic: None,
        screen_reader: None,
        physical_connection: None,
        observed_monotonic_nanoseconds: 1,
        holder: None,
        presence: None,
        is_known: false,
        last_seen_milliseconds: None,
        last_transport: None,
        display_state: None,
        usage: None,
    }
}

fn model() -> DeviceModelDescriptor {
    DeviceModelDescriptor {
        device_id: "ios-simulator:duo".to_owned(),
        kind: DeviceModelKind::Foldable3d,
        format: DeviceModelFormat::Usdz,
        sha256: "ab".repeat(32),
        byte_count: 5,
        source_revision: "xcode-17A1:SharedFrameworks/V68.usdz@1700000000".to_owned(),
        variants: vec!["Dark".to_owned(), "Light".to_owned()],
        metadata: metadata(),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn start_device(&self, selector: &str, cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        self.harness.record(format!("{selector}{}", if cold_boot { " cold" } else { "" }));
        Ok(DeviceStartReceipt {
            device: device(DeviceObservedState::Started),
            already_started: false,
            metadata: metadata(),
        })
    }

    async fn stop_device(&self, _selector: &str) -> TrailClientResult<DeviceStopReceipt> {
        Ok(DeviceStopReceipt {
            device: device(DeviceObservedState::Stopped),
            already_stopped: true,
            metadata: metadata(),
        })
    }

    async fn restart_device(&self, selector: &str) -> TrailClientResult<DeviceRestartReceipt> {
        self.harness.record(selector);
        Ok(DeviceRestartReceipt {
            device: device(DeviceObservedState::Started),
            was_stopped: false,
            metadata: metadata(),
        })
    }

    async fn resolve_device_model(&self, selector: &str) -> TrailClientResult<DeviceModelDescriptor> {
        assert_eq!(selector, "Duo");
        Ok(model())
    }

    async fn download_device_model(&self, descriptor: &DeviceModelDescriptor) -> TrailClientResult<PathBuf> {
        assert_eq!(descriptor, &model());
        self.harness.record("download");
        let staging = locked(&self.staging).clone();
        std::fs::write(&staging, [1, 2, 3, 4, 5]).unwrap();
        Ok(staging)
    }
}

#[tokio::test]
async fn devices_start_forwards_the_selector_and_emits_the_receipt() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "start", "7639d677", "--json"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["7639d677"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("devices.start"));
    assert_eq!(envelope["data"]["alreadyStarted"], json!(false));
}

#[tokio::test]
async fn devices_start_cold_boot_asks_for_a_boot_without_the_saved_snapshot() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "start", "Pixel", "--cold-boot", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), ["Pixel cold"]);
}

#[tokio::test]
async fn devices_stop_reports_an_already_stopped_device_in_text() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "stop", "iPhone 17 Pro"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert!(output.contains("iPhone 17 Pro (7639d677) was already stopped."), "{output}");
}

#[tokio::test]
async fn devices_restart_forwards_the_selector_and_emits_the_receipt() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "restart", "7639d677", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), ["7639d677"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("devices.restart"));
    assert_eq!(envelope["data"]["wasStopped"], json!(false));
}

#[tokio::test]
async fn devices_restart_reports_a_device_restarted_in_text() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "restart", "iPhone 17 Pro"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("iPhone 17 Pro (7639d677) restarted."), "{output}");
}

#[tokio::test]
async fn devices_model_describes_the_model_without_downloading_it() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "model", "Duo", "--json"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("devices.model"));
    let data = &envelope["data"];
    assert_eq!(data["deviceId"], json!("ios-simulator:duo"));
    assert_eq!(data["sha256"], json!("ab".repeat(32)));
    assert_eq!(data["byteCount"], json!(5));
    assert_eq!(data["kind"], json!("foldable3d"));
    assert_eq!(data["variants"], json!(["Dark", "Light"]));
    assert_eq!(data.get("outputPath"), None);
}

#[tokio::test]
async fn devices_model_out_writes_the_downloaded_model_and_removes_the_staging_file() {
    let folder = std::env::temp_dir().join(format!("trail-cli-model-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&folder).unwrap();
    let mut fake = Fake::new();
    let staging = folder.join("staging.usdz");
    *locked(&fake.staging) = staging.clone();
    fake.harness.current_directory = folder.clone();

    assert_eq!(run(&fake, &["devices", "model", "Duo", "--out", "duo.usdz"]).await, 0, "{}", fake.harness.errors());
    let destination = folder.join("duo.usdz");
    let written = locked(&fake.harness.files).clone();
    assert_eq!(written, [(destination.clone(), vec![1, 2, 3, 4, 5], false)]);
    assert!(!staging.exists());
    let output = fake.harness.output();
    assert!(output.contains(&format!("Written to {}", destination.display())), "{output}");
    std::fs::remove_dir_all(folder).unwrap();
}
