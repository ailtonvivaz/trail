//! `trail devices prepare`, `forget`, `delete` and how a known physical device lists.

use crate::support;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    DeviceDeleteReceipt, DeviceDescriptor, DeviceDisplayState, DeviceEnvironment, DeviceForgetReceipt, DeviceList,
    DeviceObservedState, DevicePlatform, DevicePrepareReceipt, DevicePresence, DeviceTransport,
    PhysicalDeviceConnection, ResponseMetadata, SessionList, SessionReadiness, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    devices: Vec<DeviceDescriptor>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), devices: Vec::new() }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "forget".to_owned() }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Ok(DeviceList {
            devices: self.devices.clone(),
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata(),
        })
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        Ok(SessionList { sessions: Vec::new(), metadata: metadata() })
    }

    async fn prepare_device(&self, device: &str) -> TrailClientResult<DevicePrepareReceipt> {
        self.harness.record(format!("prepare:{device}"));
        Ok(DevicePrepareReceipt { device_id: device.to_owned(), metadata: metadata() })
    }

    async fn forget_device(&self, device: &str) -> TrailClientResult<DeviceForgetReceipt> {
        self.harness.record(format!("forget:{device}"));
        Ok(DeviceForgetReceipt { device_id: device.to_owned(), metadata: metadata() })
    }

    async fn delete_device(&self, device: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        self.harness.record(format!("delete:{device}"));
        Ok(DeviceDeleteReceipt { device_id: device.to_owned(), metadata: metadata() })
    }
}

fn physical(presence: DevicePresence, last_seen_milliseconds: Option<i64>) -> DeviceDescriptor {
    let connected = presence == DevicePresence::Connected;
    DeviceDescriptor {
        device_id: "ios-device:0001".to_owned(),
        reference: "ios-1".to_owned(),
        platform: DevicePlatform::Ios,
        environment: DeviceEnvironment::Physical,
        name: "Test iPhone".to_owned(),
        runtime: "iOS 27".to_owned(),
        hardware_model: None,
        model_name: None,
        manufacturer: None,
        observed_state: if connected { DeviceObservedState::Started } else { DeviceObservedState::Unavailable },
        boot_identity: None,
        session_readiness: SessionReadiness::NotProbed,
        diagnostic: None,
        screen_reader: None,
        physical_connection: connected.then(|| PhysicalDeviceConnection {
            transports: vec![DeviceTransport::Usb],
            active_transport: DeviceTransport::Usb,
            hardware_model: "iPhone".to_owned(),
            wireless_set_up: None,
            network_address: None,
        }),
        observed_monotonic_nanoseconds: 1,
        holder: None,
        presence: Some(presence),
        is_known: true,
        last_seen_milliseconds,
        last_transport: Some(DeviceTransport::Usb),
        display_state: Some(if connected { DeviceDisplayState::Connected } else { DeviceDisplayState::Disconnected }),
        usage: None,
    }
}

#[tokio::test]
async fn devices_prepare_needs_confirmation_before_calling_the_daemon() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["devices", "prepare", "ios-1", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert_eq!(fake.harness.json()["error"]["code"], "confirmation_required");
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "prepare", "ios-1", "--confirm", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), ["prepare:ios-1"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "devices.prepare");
    assert_eq!(envelope["data"]["deviceID"], "ios-1");
}

#[tokio::test]
async fn devices_forget_asks_the_daemon_to_forget_the_device_and_says_so() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "forget", "ios-1", "--confirm"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["forget:ios-1"]);
    assert_eq!(
        fake.harness.output(),
        "Forgot ios-1. If Trail was using it, `trail devices release ios-1` stops that first.\n"
    );
}

#[tokio::test]
async fn devices_forget_without_confirm_runs_nothing() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["devices", "forget", "ios-1"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn devices_delete_asks_the_daemon_to_delete_the_device_and_says_so() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["devices", "delete", "sim-1", "--confirm"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["delete:sim-1"]);
    assert_eq!(fake.harness.output(), "Deleted sim-1.\n");
}

#[tokio::test]
async fn devices_delete_without_confirm_runs_nothing() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["devices", "delete", "sim-1"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn devices_forget_and_delete_json_carry_their_envelopes() {
    for (verb, device, command) in [("forget", "ios-1", "devices.forget"), ("delete", "sim-1", "devices.delete")] {
        let fake = Fake::new();
        assert_eq!(run(&fake, &["devices", verb, device, "--confirm", "--json"]).await, 0);
        let envelope = fake.harness.json();
        assert_eq!((envelope["command"].clone(), envelope["status"].clone()), (json!(command), json!("success")));
    }
}

#[tokio::test]
async fn a_disconnected_device_lists_as_unavailable_with_no_transport() {
    let mut fake = Fake::new();
    fake.devices = vec![physical(DevicePresence::Disconnected, Some(1_700_000_000_000))];
    assert_eq!(run(&fake, &["devices", "list"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert_eq!(output.lines().next(), Some("ios-1\tunavailable\tios/physical\tfree\tTest iPhone"));
    assert!(!output.contains("(usb)"), "{output}");
}

#[tokio::test]
async fn a_connected_device_lists_as_on_with_its_transport() {
    let mut fake = Fake::new();
    fake.devices = vec![physical(DevicePresence::Connected, None)];
    assert_eq!(run(&fake, &["devices", "list"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.output(), "ios-1\ton\tios/physical(usb)\tfree\tTest iPhone\n");
}
