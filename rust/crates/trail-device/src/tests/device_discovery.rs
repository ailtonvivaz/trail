use trail_base::{TrailError, TrailErrorCode};

use super::Provider;
use crate::testing::*;
use crate::{DeviceDescriptor, DeviceDiscovery, DeviceObservedState};

fn descriptor(native: &str, name: &str, timestamp: u64) -> DeviceDescriptor {
    let mut init = device(IosSimulator, native, name, DeviceObservedState::Started).to_init();
    init.observed_monotonic_nanoseconds = timestamp;
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn discovery_merges_providers_collapses_identical_ids_and_sorts() {
    let snapshot = DeviceDiscovery::new(vec![
        Provider::listing(
            "z",
            vec![
                descriptor("B", "iPhone B", 20),
                descriptor("A", "iPhone A", 30),
            ],
        ),
        Provider::listing("a", vec![descriptor("B", "iPhone B", 10)]),
    ])
    .discover()
    .await;

    let natives: Vec<_> = snapshot
        .devices
        .iter()
        .map(|d| d.device_id.native_identifier())
        .collect();
    assert_eq!(natives, ["A", "B"]);
    assert_eq!(snapshot.devices[1].observed_monotonic_nanoseconds, 20);
    assert!(snapshot.diagnostics.is_empty());
}

#[tokio::test]
async fn conflicting_observations_are_excluded_and_diagnosed() {
    let original = descriptor("A", "Original", 10);
    let snapshot = DeviceDiscovery::new(vec![
        Provider::listing("one", vec![original.clone()]),
        Provider::listing("two", vec![descriptor("A", "Conflicting", 20)]),
    ])
    .discover()
    .await;

    assert!(snapshot.devices.is_empty());
    let codes: Vec<_> = snapshot
        .diagnostics
        .iter()
        .map(|d| d.code.as_str())
        .collect();
    assert_eq!(codes, ["device_identity_conflict"]);
    assert_eq!(
        snapshot.diagnostics[0].fields[0].value,
        original.device_id.as_str()
    );
}

#[tokio::test]
async fn one_provider_failure_does_not_hide_healthy_providers() {
    let device = descriptor("A", "iPhone", 10);
    let snapshot = DeviceDiscovery::new(vec![
        Provider::listing("healthy", vec![device.clone()]),
        Provider::failing(
            "unavailable",
            TrailError::new(TrailErrorCode::RunnerUnavailable, "Unavailable"),
        ),
    ])
    .discover()
    .await;

    assert_eq!(snapshot.devices, [device]);
    let codes: Vec<_> = snapshot
        .diagnostics
        .iter()
        .map(|d| d.code.as_str())
        .collect();
    assert_eq!(codes, ["adapter_discovery_failed"]);
    assert!(
        snapshot.diagnostics[0]
            .fields
            .iter()
            .any(|f| f.key == "cause" && f.value == "runner_unavailable")
    );
}
