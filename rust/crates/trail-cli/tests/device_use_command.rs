//! `trail devices use`, `release`, `take-over`, `wifi-on-plug` and the USE column.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    DeviceDescriptor, DeviceDisplayState, DeviceEnvironment, DeviceList, DeviceObservedState, DevicePlatform,
    DevicePresence, DeviceTakeOverReceipt, DeviceTransport, DeviceUsage, DeviceUsageClient, DeviceUsageState,
    DeviceUseReceipt, DeviceUseReleaseReceipt, PhysicalDeviceConnection, PhysicalDevicePreferences, ResponseMetadata,
    SessionList, SessionReadiness, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    devices: Vec<DeviceDescriptor>,
    wireless_on_plug: Mutex<bool>,
}

impl Fake {
    fn new(devices: Vec<DeviceDescriptor>) -> Self {
        Self { harness: Harness::new(), devices, ..Self::default() }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "use".to_owned() }
}

fn usage(state: DeviceUsageState, clients: &[(&str, &str, bool)]) -> DeviceUsage {
    DeviceUsage {
        state,
        requested: true,
        active_operations: 0,
        failure_code: None,
        failure_reason: None,
        clients: clients
            .iter()
            .map(|(kind, instance_id, active)| DeviceUsageClient {
                kind: (*kind).to_owned(),
                instance_id: (*instance_id).to_owned(),
                name: None,
                active: *active,
            })
            .collect(),
    }
}

fn phone(reference: &str, usage: Option<DeviceUsage>, display_state: DeviceDisplayState) -> DeviceDescriptor {
    DeviceDescriptor {
        device_id: format!("ios-device:{reference}"),
        reference: reference.to_owned(),
        platform: DevicePlatform::Ios,
        environment: DeviceEnvironment::Physical,
        name: format!("Phone {reference}"),
        runtime: "iOS 27".to_owned(),
        hardware_model: None,
        model_name: None,
        manufacturer: None,
        observed_state: DeviceObservedState::Started,
        boot_identity: None,
        session_readiness: SessionReadiness::NotProbed,
        diagnostic: None,
        screen_reader: None,
        physical_connection: Some(PhysicalDeviceConnection {
            transports: vec![DeviceTransport::Usb],
            active_transport: DeviceTransport::Usb,
            hardware_model: "iPhone".to_owned(),
            wireless_set_up: None,
            network_address: None,
        }),
        observed_monotonic_nanoseconds: 1,
        holder: None,
        presence: Some(DevicePresence::Connected),
        is_known: true,
        last_seen_milliseconds: None,
        last_transport: Some(DeviceTransport::Usb),
        display_state: Some(display_state),
        usage,
    }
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

    async fn take_over_device(&self, device: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        self.harness.record(format!("take-over:{device}"));
        Ok(DeviceTakeOverReceipt { device_id: device.to_owned(), previous_holder: None, metadata: metadata() })
    }

    async fn use_device(&self, device: &str) -> TrailClientResult<DeviceUseReceipt> {
        self.harness.record(format!("use:{device}"));
        Ok(DeviceUseReceipt {
            device_id: device.to_owned(),
            usage: usage(DeviceUsageState::InUse, &[]),
            metadata: metadata(),
        })
    }

    async fn release_device(&self, device: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        self.harness.record(format!("release:{device}"));
        Ok(DeviceUseReleaseReceipt { device_id: device.to_owned(), released: true, metadata: metadata() })
    }

    async fn physical_device_preferences(&self) -> TrailClientResult<PhysicalDevicePreferences> {
        Ok(PhysicalDevicePreferences { turn_on_wireless_when_plugged: *locked(&self.wireless_on_plug) })
    }

    async fn set_physical_device_preferences(
        &self,
        preferences: PhysicalDevicePreferences,
    ) -> TrailClientResult<PhysicalDevicePreferences> {
        *locked(&self.wireless_on_plug) = preferences.turn_on_wireless_when_plugged;
        Ok(preferences)
    }
}

fn used_by(clients: &[(&str, &str, bool)]) -> Fake {
    let usage = usage(DeviceUsageState::InUse, clients);
    Fake::new(vec![phone("ios-1", Some(usage), DeviceDisplayState::Connected)])
}

const RELEASE: [&str; 3] = ["devices", "release", "ios-1"];
const RELEASE_CONFIRMED: [&str; 4] = ["devices", "release", "ios-1", "--confirm"];

#[tokio::test]
async fn devices_use_asks_the_daemon_to_use_the_device_and_says_it_is_in_use() {
    let fake = Fake::new(Vec::new());
    assert_eq!(run(&fake, &["devices", "use", "ios-1"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["use:ios-1"]);
    assert!(fake.harness.output().starts_with("ios-1 is in use."), "{}", fake.harness.output());
}

#[tokio::test]
async fn devices_use_json_is_the_devices_use_envelope() {
    let fake = Fake::new(Vec::new());
    assert_eq!(run(&fake, &["devices", "use", "ios-1", "--json"]).await, 0);
    let envelope = fake.harness.json();
    assert_eq!((envelope["command"].clone(), envelope["status"].clone()), (json!("devices.use"), json!("success")));
}

#[tokio::test]
async fn devices_release_stops_a_device_nobody_else_uses_without_confirm() {
    let fake = used_by(&[]);
    assert_eq!(run(&fake, &RELEASE).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["release:ios-1"]);
    assert_eq!(fake.harness.output(), "Stopped using ios-1.\n");
}

#[tokio::test]
async fn devices_release_asks_for_confirm_while_an_agent_or_a_cli_uses_the_device() {
    for kind in ["mcp", "cli"] {
        let fake = used_by(&[(kind, "other-1", true)]);
        assert_ne!(run(&fake, &RELEASE).await, 0, "{kind}");
        assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{kind}");
        assert_eq!(run(&fake, &RELEASE_CONFIRMED).await, 0, "{kind}");
        assert_eq!(fake.harness.calls(), ["release:ios-1"], "{kind}");
    }
}

#[tokio::test]
async fn devices_release_does_not_ask_for_a_cli_whose_command_ended() {
    let fake = used_by(&[("cli", "me", false)]);
    assert_eq!(run(&fake, &RELEASE).await, 0);
    assert_eq!(fake.harness.calls(), ["release:ios-1"]);
}

#[tokio::test]
async fn devices_release_still_asks_for_an_agent_that_is_only_in_its_grace() {
    let fake = used_by(&[("mcp", "agent", false)]);
    assert_ne!(run(&fake, &RELEASE).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn devices_take_over_needs_confirm_and_says_what_it_ends() {
    let fake = Fake::new(Vec::new());
    assert_ne!(run(&fake, &["devices", "take-over", "ios-1"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert_eq!(run(&fake, &["devices", "take-over", "ios-1", "--confirm"]).await, 0);
    assert_eq!(fake.harness.calls(), ["take-over:ios-1"]);
}

#[tokio::test]
async fn devices_take_over_without_confirm_fails_with_confirmation_required_effect_and_summary() {
    let fake = Fake::new(Vec::new());
    assert_ne!(run(&fake, &["devices", "take-over", "ios-1"]).await, 0);
    let errors = fake.harness.errors();
    assert!(errors.contains("confirmation_required"), "{errors}");
    assert!(errors.contains("device_take_over"), "{errors}");
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn devices_release_does_not_ask_when_only_a_desktop_window_uses_the_device() {
    let fake = used_by(&[("desktop", "desk-1", true)]);
    assert_eq!(run(&fake, &RELEASE).await, 0);
    assert_eq!(fake.harness.calls(), ["release:ios-1"]);
}

#[tokio::test]
async fn devices_release_of_a_device_the_list_does_not_show_needs_confirm() {
    let fake = Fake::new(Vec::new());
    assert_ne!(run(&fake, &RELEASE).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert_eq!(run(&fake, &RELEASE_CONFIRMED).await, 0);
    assert_eq!(fake.harness.calls(), ["release:ios-1"]);
}

#[tokio::test]
async fn wifi_on_plug_prints_the_value_sets_it_and_prints_it_again() {
    let fake = Fake::new(Vec::new());
    assert_eq!(run(&fake, &["devices", "wifi-on-plug"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.output(), "wifi-on-plug: off\n");
    assert_eq!(run(&fake, &["devices", "wifi-on-plug", "on"]).await, 0);
    assert!(*locked(&fake.wireless_on_plug));
    assert!(fake.harness.output().ends_with("wifi-on-plug: on\n"));
    assert_eq!(run(&fake, &["devices", "wifi-on-plug", "off"]).await, 0);
    assert!(!*locked(&fake.wireless_on_plug));
}

#[tokio::test]
async fn wifi_on_plug_rejects_a_value_that_is_not_on_or_off() {
    let fake = Fake::new(Vec::new());
    assert_ne!(run(&fake, &["devices", "wifi-on-plug", "maybe"]).await, 0);
}

#[tokio::test]
async fn the_list_has_a_use_column_with_free_this_trail_and_other_trail() {
    let free = || Some(usage(DeviceUsageState::Free, &[]));
    let used = |state| Some(usage(state, &[]));
    let fake = Fake::new(vec![
        phone("a", free(), DeviceDisplayState::Connected),
        phone("b", used(DeviceUsageState::Opening), DeviceDisplayState::Opening),
        phone("c", used(DeviceUsageState::InUse), DeviceDisplayState::InUse),
        phone("d", used(DeviceUsageState::Reconnecting), DeviceDisplayState::Reconnecting),
        phone("e", used(DeviceUsageState::Failed), DeviceDisplayState::Failed),
        phone("f", free(), DeviceDisplayState::InUseByOtherTrail),
    ]);
    assert_eq!(run(&fake, &["devices", "list"]).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    let columns: Vec<Vec<&str>> = output.lines().map(|line| line.split('\t').collect()).collect();
    let column = |index: usize| columns.iter().map(|row| row[index]).collect::<Vec<_>>();
    assert_eq!(column(3), ["free", "thisTrail", "thisTrail", "thisTrail", "thisTrail", "otherTrail"], "{output}");
    assert_eq!(column(1), ["on"; 6], "{output}");
}
