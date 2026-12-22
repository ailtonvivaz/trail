use std::collections::{HashMap, HashSet};

use trail_base::DevicePlatform;
use trail_runtime::{DeviceUsage, DeviceUsageState};

use crate::testing::*;
use crate::{
    DEFAULT_LAST_SEEN_WRITE_THROTTLE_MILLISECONDS, DeviceDescriptor, DeviceDescriptorInit,
    DeviceDiscoverySnapshot, DeviceDisplayState, DeviceId, DeviceObservedState, DevicePresence,
    DeviceTransport, DiagnosticField, KnownDevice, KnownDeviceMerge, KnownDeviceMergeInput,
    KnownDeviceMergeResult, PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};

struct Physical {
    name: &'static str,
    runtime: &'static str,
    transport: DeviceTransport,
    diagnostic: Option<SafeDiagnostic>,
    manufacturer: Option<&'static str>,
}

impl Default for Physical {
    fn default() -> Self {
        Self {
            name: "Test iPhone",
            runtime: "iOS 27.1",
            transport: DeviceTransport::Usb,
            diagnostic: None,
            manufacturer: None,
        }
    }
}

impl Physical {
    fn descriptor(self) -> DeviceDescriptor {
        let state = match self.diagnostic {
            None => DeviceObservedState::Started,
            Some(_) => DeviceObservedState::Unavailable,
        };
        let mut init =
            DeviceDescriptorInit::new(id(IosDevice, "iphone-1"), self.name, self.runtime, state, 1);
        init.manufacturer = self.manufacturer.map(str::to_owned);
        init.diagnostic = self.diagnostic;
        init.physical_connection = Some(
            PhysicalDeviceConnection::new(
                [self.transport],
                self.transport,
                "iPhone18,1",
                None,
                None,
            )
            .unwrap(),
        );
        DeviceDescriptor::new(init).unwrap()
    }
}

fn physical() -> DeviceDescriptor {
    Physical::default().descriptor()
}

fn simulator(started: bool) -> DeviceDescriptor {
    let state = if started {
        DeviceObservedState::Started
    } else {
        DeviceObservedState::Stopped
    };
    device(IosSimulator, "SIM-1", "Test Sim", state)
}

fn snapshot(devices: Vec<DeviceDescriptor>) -> DeviceDiscoverySnapshot {
    DeviceDiscoverySnapshot::new(devices, Vec::new())
}

fn present(snapshot: &DeviceDiscoverySnapshot) -> HashSet<DeviceId> {
    snapshot
        .devices
        .iter()
        .filter(|device| device.presence == Some(DevicePresence::Connected))
        .map(|device| device.device_id.clone())
        .collect()
}

fn input(
    devices: Vec<DeviceDescriptor>,
    known: Vec<KnownDevice>,
    now: i64,
) -> KnownDeviceMergeInput {
    KnownDeviceMergeInput::new(snapshot(devices), known, now)
}

fn merge(
    devices: Vec<DeviceDescriptor>,
    known: Vec<KnownDevice>,
    now: i64,
) -> KnownDeviceMergeResult {
    KnownDeviceMerge::merge(input(devices, known, now))
}

/// The merge that follows `previous` in the same daemon.
fn next(
    previous: &KnownDeviceMergeResult,
    devices: Vec<DeviceDescriptor>,
    now: i64,
) -> KnownDeviceMergeResult {
    let mut input = input(devices, previous.known.clone(), now);
    input.previously_present = present(&previous.snapshot);
    KnownDeviceMerge::merge(input)
}

fn record(native: &str, name: &str, runtime: &str) -> KnownDevice {
    KnownDevice::new(
        id(IosDevice, native),
        DevicePlatform::Ios,
        name,
        runtime,
        1,
        1,
    )
}

fn physical_entry(result: &KnownDeviceMergeResult) -> &DeviceDescriptor {
    result
        .snapshot
        .devices
        .iter()
        .find(|d| d.device_id.namespace() == IosDevice)
        .unwrap()
}

#[test]
fn the_model_name_is_remembered() {
    let named = physical()
        .with_model_name(Some("iPhone 17 Pro".into()))
        .unwrap();
    let first = merge(vec![named], Vec::new(), 1_000);
    assert_eq!(first.known[0].model_name.as_deref(), Some("iPhone 17 Pro"));
    assert_eq!(
        first.snapshot.devices[0].model_name.as_deref(),
        Some("iPhone 17 Pro")
    );

    let unnamed = merge(vec![physical()], first.known, 2_000);
    assert_eq!(
        unnamed.snapshot.devices[0].model_name.as_deref(),
        Some("iPhone 17 Pro")
    );

    let gone = next(&unnamed, Vec::new(), 3_000);
    assert_eq!(
        gone.snapshot.devices[0].presence,
        Some(DevicePresence::Disconnected)
    );
    assert_eq!(
        gone.snapshot.devices[0].model_name.as_deref(),
        Some("iPhone 17 Pro")
    );
}

#[test]
fn the_manufacturer_is_remembered() {
    let samsung = Physical {
        manufacturer: Some("samsung"),
        ..Default::default()
    }
    .descriptor();
    let first = merge(vec![samsung], Vec::new(), 1_000);
    assert_eq!(first.known[0].manufacturer.as_deref(), Some("samsung"));
    assert_eq!(
        first.snapshot.devices[0].manufacturer.as_deref(),
        Some("samsung")
    );

    let unread = merge(vec![physical()], first.known, 2_000);
    assert_eq!(
        unread.snapshot.devices[0].manufacturer.as_deref(),
        Some("samsung")
    );

    let gone = next(&unread, Vec::new(), 3_000);
    assert_eq!(
        gone.snapshot.devices[0].presence,
        Some(DevicePresence::Disconnected)
    );
    assert_eq!(
        gone.snapshot.devices[0].manufacturer.as_deref(),
        Some("samsung")
    );
}

#[test]
fn a_gone_device_carries_the_adapters_explanation() {
    let first = merge(vec![physical()], Vec::new(), 1_000);
    let why = SafeDiagnostic::new(
        PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
        "The iPhone is asleep; wake it or connect the cable.",
        vec![DiagnosticField::new("networkLoss", "sleepy")],
    );
    let mut input = input(Vec::new(), first.known.clone(), 2_000);
    input.previously_present = present(&first.snapshot);
    input.disconnection_explanations = HashMap::from([(physical().device_id, why.clone())]);
    let gone = KnownDeviceMerge::merge(input);
    assert_eq!(
        gone.snapshot.devices[0].presence,
        Some(DevicePresence::Disconnected)
    );
    assert_eq!(gone.snapshot.devices[0].diagnostic, Some(why));
}

#[test]
fn a_model_name_change_keeps_every_other_field_and_drops_an_empty_name() {
    let device = Physical {
        transport: DeviceTransport::Network,
        ..Default::default()
    }
    .descriptor();
    let named = device
        .with_model_name(Some("iPhone 17 Pro".into()))
        .unwrap();
    assert_eq!(named.model_name.as_deref(), Some("iPhone 17 Pro"));
    assert_eq!(named.with_model_name(None).unwrap(), device);
    assert_eq!(
        device
            .with_model_name(Some(String::new()))
            .unwrap()
            .model_name,
        None
    );
}

fn gone_init(
    state: DeviceObservedState,
    diagnostic: PhysicalDeviceDiagnostic,
) -> DeviceDescriptorInit {
    let mut init = DeviceDescriptorInit::new(id(IosDevice, "gone"), "Gone", "iOS 27.1", state, 1);
    init.diagnostic = Some(diagnostic.diagnostic());
    init.presence = Some(DevicePresence::Disconnected);
    init
}

#[test]
fn a_disconnected_physical_device_is_unavailable_and_says_so() {
    let gone = DeviceDescriptor::new(gone_init(
        DeviceObservedState::Unavailable,
        PhysicalDeviceDiagnostic::DeviceDisconnected,
    ))
    .unwrap();
    assert!(gone.physical_connection.is_none());
    assert_eq!(gone.presence, Some(DevicePresence::Disconnected));

    for (state, diagnostic) in [
        (
            DeviceObservedState::Started,
            PhysicalDeviceDiagnostic::DeviceDisconnected,
        ),
        (
            DeviceObservedState::Stopped,
            PhysicalDeviceDiagnostic::DeviceDisconnected,
        ),
        (
            DeviceObservedState::Unavailable,
            PhysicalDeviceDiagnostic::DeviceUntrusted,
        ),
    ] {
        assert!(DeviceDescriptor::new(gone_init(state, diagnostic)).is_err());
    }
}

#[test]
fn a_connected_physical_device_needs_its_connection() {
    let mut init = DeviceDescriptorInit::new(
        id(IosDevice, "x"),
        "X",
        "iOS 27.1",
        DeviceObservedState::Started,
        1,
    );
    assert!(DeviceDescriptor::new(init.clone()).is_err());
    init.presence = Some(DevicePresence::Connected);
    assert!(DeviceDescriptor::new(init).is_err());
}

#[test]
fn a_physical_device_defaults_to_connected_and_a_virtual_one_has_no_presence() {
    assert_eq!(physical().presence, Some(DevicePresence::Connected));
    assert!(!physical().is_known);
    let sim = simulator(true);
    assert_eq!(sim.presence, None);
    assert!(sim.is_known);
    let mut init = sim.to_init();
    init.presence = Some(DevicePresence::Connected);
    assert!(DeviceDescriptor::new(init).is_err());
}

#[test]
fn a_new_physical_device_is_recorded_and_listed_as_connected_and_known() {
    let result = merge(vec![physical(), simulator(true)], Vec::new(), 1_000);
    assert!(result.changed);
    assert_eq!(result.known.len(), 1);
    assert_eq!(result.known[0].first_seen_milliseconds, 1_000);
    assert_eq!(result.known[0].last_seen_milliseconds, 1_000);
    assert_eq!(result.known[0].last_transport, Some(DeviceTransport::Usb));
    assert_eq!(
        result.known[0].hardware_model.as_deref(),
        Some("iPhone18,1")
    );
    let phone = physical_entry(&result);
    assert_eq!(phone.presence, Some(DevicePresence::Connected));
    assert!(phone.is_known);
    assert_eq!(phone.last_transport, Some(DeviceTransport::Usb));
    assert_eq!(phone.last_seen_milliseconds, None);
}

#[test]
fn a_present_device_that_matches_its_record_does_not_rewrite_the_file() {
    let first = merge(vec![physical()], Vec::new(), 1_000);
    let second = next(&first, vec![physical()], 9_000);
    assert!(!second.changed);
    assert_eq!(second.known[0].last_seen_milliseconds, 9_000);
    assert_eq!(second.known[0].first_seen_milliseconds, 1_000);
}

#[test]
fn last_seen_is_written_only_past_the_throttle() {
    let throttle = DEFAULT_LAST_SEEN_WRITE_THROTTLE_MILLISECONDS;
    assert_eq!(throttle, 600_000);
    let first = merge(vec![physical()], Vec::new(), 1_000);
    assert!(!next(&first, vec![physical()], 1_000 + throttle - 1).changed);
    let late = next(&first, vec![physical()], 1_000 + throttle);
    assert!(late.changed);
    assert_eq!(late.known[0].last_seen_milliseconds, 1_000 + throttle);
    let mut custom = input(vec![physical()], first.known.clone(), 1_500);
    custom.previously_present = present(&first.snapshot);
    custom.last_seen_write_throttle_milliseconds = 500;
    assert!(KnownDeviceMerge::merge(custom).changed);
}

#[test]
fn an_absent_device_after_a_restart_keeps_the_last_time_it_was_seen() {
    let first = merge(vec![physical()], Vec::new(), 1_000);
    let seen_later = next(&first, vec![physical()], 50_000);
    let restarted = merge(Vec::new(), seen_later.known, 900_000);
    assert_eq!(
        restarted.snapshot.devices[0].last_seen_milliseconds,
        Some(50_000)
    );
}

#[test]
fn changed_metadata_updates_the_record_and_keeps_first_seen() {
    let first = merge(vec![physical()], Vec::new(), 1_000);
    let renamed = Physical {
        name: "Renamed",
        runtime: "iOS 27.2",
        transport: DeviceTransport::Network,
        ..Default::default()
    };
    let second = next(&first, vec![renamed.descriptor()], 5_000);
    assert!(second.changed);
    let record = &second.known[0];
    assert_eq!(record.name, "Renamed");
    assert_eq!(record.runtime, "iOS 27.2");
    assert_eq!(record.last_transport, Some(DeviceTransport::Network));
    assert_eq!(record.first_seen_milliseconds, 1_000);
}

#[test]
fn a_device_that_disappears_is_listed_disconnected_and_stamped_on_the_way_out() {
    let first = merge(vec![physical(), simulator(true)], Vec::new(), 1_000);
    let gone = next(&first, vec![simulator(true)], 7_000);
    assert!(gone.changed);
    assert_eq!(gone.known[0].last_seen_milliseconds, 7_000);
    let phone = physical_entry(&gone);
    assert_eq!(phone.presence, Some(DevicePresence::Disconnected));
    assert_eq!(phone.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(
        phone.diagnostic.as_ref().unwrap().code,
        "device_disconnected"
    );
    assert_eq!(phone.name, "Test iPhone");
    assert_eq!(phone.runtime, "iOS 27.1");
    assert_eq!(phone.last_seen_milliseconds, Some(7_000));
    assert_eq!(phone.last_transport, Some(DeviceTransport::Usb));
    assert!(phone.physical_connection.is_none());
    assert!(phone.is_known);

    let still = next(&gone, vec![simulator(true)], 99_000);
    assert!(!still.changed);
    assert_eq!(still.known[0].last_seen_milliseconds, 7_000);
}

#[test]
fn a_record_read_at_startup_is_listed_disconnected_without_a_rewrite() {
    let mut old = record("old", "Old", "iOS 26.4");
    old.first_seen_milliseconds = 10;
    old.last_seen_milliseconds = 20;
    old.last_transport = Some(DeviceTransport::Network);
    let result = merge(Vec::new(), vec![old], 500);
    assert!(!result.changed);
    assert_eq!(result.snapshot.devices.len(), 1);
    assert_eq!(
        result.snapshot.devices[0].presence,
        Some(DevicePresence::Disconnected)
    );
    assert_eq!(result.snapshot.devices[0].last_seen_milliseconds, Some(20));
}

#[test]
fn a_device_that_comes_back_is_connected_again() {
    let first = merge(vec![physical()], Vec::new(), 1);
    let gone = next(&first, Vec::new(), 2);
    let back = merge(vec![physical()], gone.known, 3);
    assert!(!back.changed);
    assert_eq!(
        back.snapshot.devices[0].presence,
        Some(DevicePresence::Connected)
    );
}

#[test]
fn a_virtual_device_passes_through_untouched() {
    let sim = simulator(false);
    let result = merge(vec![sim.clone()], Vec::new(), 1);
    assert!(!result.changed);
    assert!(result.known.is_empty());
    assert_eq!(result.snapshot.devices, [sim]);
}

fn state(device: &DeviceDescriptor, held: bool, usage: Option<&DeviceUsage>) -> DeviceDisplayState {
    DeviceDisplayState::derive(device, held, false, usage)
}

#[test]
fn display_state_follows_the_precedence() {
    use DeviceDisplayState as S;
    assert_eq!(state(&simulator(false), false, None), S::Off);
    assert_eq!(state(&simulator(true), false, None), S::On);
    assert_eq!(state(&simulator(true), true, None), S::InUseByOtherTrail);

    let booting = device(IosSimulator, "B", "B", DeviceObservedState::Transitioning);
    assert_eq!(state(&booting, false, None), S::Starting);
    assert_eq!(
        DeviceDisplayState::derive(&booting, false, true, None),
        S::Stopping
    );
    assert_eq!(state(&booting, true, None), S::Starting);

    assert_eq!(state(&physical(), false, None), S::Connected);
    assert_eq!(state(&physical(), true, None), S::InUseByOtherTrail);
    let untrusted = Physical {
        diagnostic: Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic()),
        ..Default::default()
    }
    .descriptor();
    assert_eq!(state(&untrusted, false, None), S::NeedsAttention);
    assert_eq!(state(&untrusted, true, None), S::InUseByOtherTrail);

    let gone = merge(Vec::new(), vec![record("iphone-1", "Gone", "iOS 27")], 2)
        .snapshot
        .devices
        .remove(0);
    assert_eq!(state(&gone, false, None), S::Disconnected);
    assert_eq!(state(&gone, true, None), S::Disconnected);
}

#[test]
fn display_state_reads_the_use_axis() {
    use DeviceDisplayState as S;
    let usage = |state| DeviceUsage::new(state, true);
    let connected = physical();
    for (use_state, expected) in [
        (DeviceUsageState::Opening, S::Opening),
        (DeviceUsageState::Reconnecting, S::Reconnecting),
        (DeviceUsageState::InUse, S::InUse),
        (DeviceUsageState::Failed, S::Failed),
    ] {
        assert_eq!(state(&connected, false, Some(&usage(use_state))), expected);
    }
    assert_eq!(
        state(&connected, false, Some(&DeviceUsage::free())),
        S::Connected
    );
    let mut busy = DeviceUsage::free();
    busy.active_operations = 2;
    assert_eq!(state(&connected, false, Some(&busy)), S::Connected);
    assert_eq!(
        state(&connected, true, Some(&usage(DeviceUsageState::InUse))),
        S::InUseByOtherTrail
    );
    let untrusted = Physical {
        diagnostic: Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic()),
        ..Default::default()
    }
    .descriptor();
    assert_eq!(
        state(&untrusted, false, Some(&usage(DeviceUsageState::InUse))),
        S::NeedsAttention
    );

    let gone = |transport: Option<DeviceTransport>,
                had_wireless: Option<bool>,
                why: Option<SafeDiagnostic>| {
        let mut known = record("iphone-1", "Gone", "iOS 27");
        known.last_transport = transport;
        known.last_had_wireless_route = had_wireless;
        let mut input = input(Vec::new(), vec![known], 2);
        if let Some(why) = why {
            input
                .disconnection_explanations
                .insert(physical().device_id, why);
        }
        KnownDeviceMerge::merge(input).snapshot.devices.remove(0)
    };
    let reconnecting = usage(DeviceUsageState::Reconnecting);
    let free = DeviceUsage::free();
    let wireless = gone(Some(DeviceTransport::Network), None, None);
    let cable = gone(Some(DeviceTransport::Usb), None, None);
    let cable_with_wireless = gone(Some(DeviceTransport::Usb), Some(true), None);
    assert_eq!(
        state(&wireless, false, Some(&reconnecting)),
        S::Reconnecting
    );
    assert_eq!(state(&cable, false, Some(&reconnecting)), S::Disconnected);
    assert_eq!(
        state(&cable_with_wireless, false, Some(&reconnecting)),
        S::Reconnecting
    );
    assert_eq!(
        state(&gone(None, None, None), false, Some(&reconnecting)),
        S::Disconnected
    );
    assert_eq!(state(&wireless, false, Some(&free)), S::Disconnected);
    let denied = gone(
        Some(DeviceTransport::Network),
        Some(true),
        Some(
            PhysicalDeviceDiagnostic::LocalNetworkDenied
                .diagnostic_with_message("Allow Trail.", Vec::new()),
        ),
    );
    assert_eq!(
        denied.diagnostic.as_ref().unwrap().code,
        "local_network_denied"
    );
    assert_eq!(state(&denied, false, Some(&reconnecting)), S::Disconnected);
    assert_eq!(state(&wireless, true, Some(&reconnecting)), S::Reconnecting);

    let held = usage(DeviceUsageState::InUse);
    assert_eq!(state(&simulator(true), false, Some(&held)), S::InUse);
    assert_eq!(state(&simulator(true), false, Some(&free)), S::On);
    assert_eq!(state(&simulator(false), false, Some(&held)), S::Off);
}

#[test]
fn a_known_device_round_trips_through_json() {
    let mut known = KnownDevice::new(
        id(AndroidDevice, "TESTSERIAL01"),
        DevicePlatform::Android,
        "Pixel",
        "Android 16",
        1,
        2,
    );
    known.hardware_model = Some("Pixel 10".into());
    known.last_transport = Some(DeviceTransport::Network);
    let json = serde_json::to_string(&known).unwrap();
    assert!(json.contains(r#""deviceID":"android-device:TESTSERIAL01""#));
    assert_eq!(serde_json::from_str::<KnownDevice>(&json).unwrap(), known);
}

#[test]
fn a_remembered_wifi_device_deferred_to_another_trail_stays_connected() {
    let phone = id(IosDevice, "00008150-001A2B3C4D5E6F70");
    let mut known = record("00008150-001A2B3C4D5E6F70", "iPhone de Ada", "iOS 27.2");
    known.hardware_model = Some("iPhone18,2".into());
    known.last_transport = Some(DeviceTransport::Network);
    known.last_had_wireless_route = Some(true);
    let mut input = input(Vec::new(), vec![known], 500);
    input.deferred_network_devices = HashSet::from([phone]);
    let merged = KnownDeviceMerge::merge(input);
    let descriptor = &merged.snapshot.devices[0];
    assert_eq!(descriptor.name, "iPhone de Ada");
    assert_eq!(descriptor.runtime, "iOS 27.2");
    assert_eq!(descriptor.presence, Some(DevicePresence::Connected));
    let connection = descriptor.physical_connection.as_ref().unwrap();
    assert_eq!(connection.transports, [DeviceTransport::Network]);
    assert_eq!(connection.network_address, None);
    assert!(!merged.changed);
    assert_eq!(
        state(descriptor, true, None),
        DeviceDisplayState::InUseByOtherTrail
    );
}
