//! What the host has for each platform, asked of every adapter without using a device.

use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DiagnosticField, HostReadinessStatus};
use trail_session::SessionAdapter;
use trail_session::testing::{FakeSessionAdapter, FakeSessionStage, FakeStageFault};

fn adapter(id: &str, namespace: DeviceNamespace, devices: Vec<DeviceDescriptor>) -> Arc<FakeSessionAdapter> {
    Arc::new(FakeSessionAdapter::with_fixtures(id, namespace, devices, None, None, None))
}

fn application(adapters: Vec<Arc<dyn SessionAdapter>>) -> (Arc<DaemonApplication>, tempfile::TempDir) {
    let runtime =
        DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new("host-readiness-tests", adapters)).unwrap();
    let directory = tempfile::tempdir().unwrap();
    let configuration =
        DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
    (DaemonApplication::new(configuration), directory)
}

#[tokio::test]
async fn provider_probes_are_aggregated_in_order_without_creating_session_activity() {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, "readiness-device").unwrap();
    let device = DeviceDescriptor::new(DeviceDescriptorInit::new(
        id,
        "Readiness Device",
        "Test Runtime",
        DeviceObservedState::Stopped,
        1,
    ))
    .unwrap();
    let ios = adapter("ios-simulator", DeviceNamespace::IosSimulator, vec![device]);
    let android = adapter("android-emulator", DeviceNamespace::AndroidEmulator, Vec::new());
    let (application, _directory) = application(vec![android, ios]);

    let report = application.host_readiness().await.unwrap();

    assert!(report.can_use_trail);
    let probes: Vec<_> = report.probes.iter().map(|probe| (probe.adapter_id.as_str(), probe.status)).collect();
    assert_eq!(
        probes,
        [("ios-simulator", HostReadinessStatus::Ready), ("android-emulator", HostReadinessStatus::Blocked)]
    );
    assert_eq!(
        report.probes[1].diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some("host_platform_has_no_devices")
    );
    assert!(application.session_snapshots().unwrap().is_empty());
    application.begin_shutdown().await;
}

#[tokio::test]
async fn one_failed_provider_becomes_an_unavailable_typed_probe() {
    let android = adapter("android-emulator", DeviceNamespace::AndroidEmulator, Vec::new());
    android.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::HostTransportUnavailable, "ADB is unavailable."))),
        FakeSessionStage::Discovery,
    );
    let (application, _directory) = application(vec![android]);

    let report = application.host_readiness().await.unwrap();

    assert!(!report.can_use_trail);
    let probe = &report.probes[0];
    assert_eq!(probe.status, HostReadinessStatus::Unavailable);
    let diagnostic = probe.diagnostic.as_ref().expect("a diagnostic");
    assert_eq!(diagnostic.code, "host_readiness_probe_failed");
    assert!(diagnostic.fields.contains(&DiagnosticField::new("cause", "host_transport_unavailable")));
    assert!(application.session_snapshots().unwrap().is_empty());
    application.begin_shutdown().await;
}
