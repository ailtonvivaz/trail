#![cfg(target_os = "macos")]

use std::collections::HashMap;

use trail_base::{TrailErrorCode, TrailErrorDetail};
use trail_device::{
    DeviceDescriptor, DeviceEnvironment, DeviceObservedState, DevicePlatform, SessionReadiness,
};
use trail_ios_toolchain::{IosSimulatorDiscoveryParser, parse_ios_simulator_device_type_names};

fn parse(fixture: &str, observed: u64) -> Vec<DeviceDescriptor> {
    IosSimulatorDiscoveryParser::parse(fixture.as_bytes(), observed).unwrap()
}

fn identifiers(devices: &[DeviceDescriptor]) -> Vec<&str> {
    devices.iter().map(|device| device.device_id.native_identifier()).collect()
}

#[test]
fn discovery_keeps_available_ios_simulators_and_orders_them() {
    let devices = parse(
        r#"
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.tvOS-18-0": [
              { "udid": "TV", "name": "Apple TV", "state": "Booted", "isAvailable": true,
                "lastBootedAt": "2026-07-30T10:00:00Z" }
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-18-4": [
              { "udid": "Z", "name": "iPhone Z", "state": "Shutdown", "isAvailable": true,
                "lastBootedAt": "2026-07-29T10:00:00Z" },
              { "udid": "UNAVAILABLE", "name": "iPhone B", "state": "Shutdown", "isAvailable": false }
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              { "udid": "A", "name": "iPhone A", "state": "Booted", "isAvailable": true,
                "lastBootedAt": "2026-07-30T10:00:00Z",
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo" }
            ]
          }
        }
        "#,
        42,
    );

    assert_eq!(identifiers(&devices), ["A", "Z"]);
    let started = &devices[0];
    assert_eq!(started.platform, DevicePlatform::Ios);
    assert_eq!(started.environment, DeviceEnvironment::Simulator);
    assert_eq!(started.runtime, "com.apple.CoreSimulator.SimRuntime.iOS-18-5");
    assert_eq!(started.hardware_model.as_deref(), Some("com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"));
    assert_eq!(devices[1].hardware_model, None);
    assert_eq!(started.observed_state, DeviceObservedState::Started);
    assert_eq!(started.session_readiness, SessionReadiness::NotProbed);
    assert_eq!(started.observed_monotonic_nanoseconds, 42);
    assert_eq!(
        started.boot_identity.as_deref(),
        Some("simctl-boot:43:com.apple.CoreSimulator.SimRuntime.iOS-18-5:20:2026-07-30T10:00:00Z")
    );

    let stopped = &devices[1];
    assert_eq!(stopped.observed_state, DeviceObservedState::Stopped);
    assert_eq!(stopped.boot_identity, None);
}

#[test]
fn every_simctl_lifecycle_state_maps_without_treating_readiness_as_device_state() {
    let devices = parse(
        r#"
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-19-0": [
              { "udid": "booted", "name": "1", "state": "Booted", "isAvailable": true, "lastBootedAt": "boot-1" },
              { "udid": "shutdown", "name": "2", "state": "Shutdown", "isAvailable": true, "lastBootedAt": "old-boot" },
              { "udid": "creating", "name": "3", "state": "Creating", "isAvailable": true },
              { "udid": "booting", "name": "4", "state": "Booting", "isAvailable": true, "lastBootedAt": "old-boot" },
              { "udid": "shutting-down", "name": "5", "state": "Shutting Down", "isAvailable": true },
              { "udid": "unavailable-state", "name": "6", "state": "Unavailable", "isAvailable": true },
              { "udid": "future", "name": "7", "state": "A Future State", "isAvailable": true },
              { "udid": "missing", "name": "8", "isAvailable": true }
            ]
          }
        }
        "#,
        7,
    );
    let by_id: HashMap<&str, &DeviceDescriptor> =
        devices.iter().map(|device| (device.device_id.native_identifier(), device)).collect();

    for (identifier, state) in [
        ("booted", DeviceObservedState::Started),
        ("shutdown", DeviceObservedState::Stopped),
        ("creating", DeviceObservedState::Transitioning),
        ("booting", DeviceObservedState::Transitioning),
        ("shutting-down", DeviceObservedState::Transitioning),
        ("unavailable-state", DeviceObservedState::Unavailable),
        ("future", DeviceObservedState::Unknown),
        ("missing", DeviceObservedState::Unknown),
    ] {
        assert_eq!(by_id[identifier].observed_state, state, "{identifier}");
    }
    assert_eq!(by_id["booting"].boot_identity, None);
    assert!(devices.iter().all(|device| device.session_readiness == SessionReadiness::NotProbed));
}

#[test]
fn boot_identity_is_stable_and_changes_with_the_runtime_or_the_last_boot() {
    let identity = |runtime: &str, last_booted_at: &str, observed| {
        let fixture = format!(
            r#"{{"devices":{{"{runtime}":[{{"udid":"A","name":"iPhone","state":"Booted","isAvailable":true,"lastBootedAt":"{last_booted_at}"}}]}}}}"#
        );
        parse(&fixture, observed).remove(0).boot_identity
    };
    let runtime_a = "com.apple.CoreSimulator.SimRuntime.iOS-18-5";
    let runtime_b = "com.apple.CoreSimulator.SimRuntime.iOS-18-6";
    let first = identity(runtime_a, "boot-a", 1);

    assert_eq!(first, identity(runtime_a, "boot-a", 2));
    assert_ne!(first, identity(runtime_a, "boot-b", 3));
    assert_ne!(first, identity(runtime_b, "boot-a", 4));
}

#[test]
fn a_booted_simulator_stays_discoverable_without_last_booted_at() {
    let devices = parse(
        r#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"A","name":"iPhone","state":"Booted","isAvailable":true}]}}"#,
        1,
    );

    assert_eq!(devices[0].observed_state, DeviceObservedState::Started);
    assert_eq!(devices[0].boot_identity, None);
}

#[test]
fn legacy_availability_fields_are_respected_and_a_missing_name_falls_back_to_the_udid() {
    let devices = parse(
        r#"
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
              { "udid": "AVAILABLE", "state": "Shutdown", "availability": "(available)" },
              { "udid": "NO-RUNTIME", "name": "No runtime", "state": "Shutdown",
                "availability": "(unavailable, runtime profile not found)" },
              { "udid": "ERROR", "name": "Error", "state": "Shutdown",
                "availabilityError": "runtime profile not found" }
            ]
          }
        }
        "#,
        1,
    );

    assert_eq!(identifiers(&devices), ["AVAILABLE"]);
    assert_eq!(devices[0].name, "AVAILABLE");
}

#[test]
fn missing_devices_produce_an_empty_result() {
    assert!(parse(r#"{"version": 1}"#, 1).is_empty());
}

#[test]
fn malformed_simctl_output_fails_with_a_retryable_transport_error() {
    let error = IosSimulatorDiscoveryParser::parse(b"not-json", 1).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(error.details, vec![TrailErrorDetail::new("source", "xcrun simctl list devices --json")]);
}

#[test]
fn device_type_names_come_by_identifier_and_types_without_a_name_are_skipped() {
    let names = parse_ios_simulator_device_type_names(
        br#"
        {
          "devicetypes": [
            { "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", "name": "iPhone 17 Pro",
              "modelIdentifier": "iPhone18,1", "bundlePath": "/x/iPhone 17 Pro.simdevicetype" },
            { "identifier": "com.apple.CoreSimulator.SimDeviceType.Unnamed", "name": "  " },
            { "identifier": "com.apple.CoreSimulator.SimDeviceType.NoName" }
          ]
        }
        "#,
    )
    .unwrap();

    assert_eq!(
        names,
        HashMap::from([(
            "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro".to_owned(),
            "iPhone 17 Pro".to_owned()
        )])
    );
}
