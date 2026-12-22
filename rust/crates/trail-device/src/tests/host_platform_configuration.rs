use std::sync::Arc;

use trail_base::{DeviceNamespace, DevicePlatform, TrailError, TrailErrorCode};

use super::Provider;
use crate::{
    DeviceDiscovery, DeviceDiscoveryProvider, HostPlatformConfiguration, HostPlatformSetup,
    HostPlatformSetupReason, HostReadinessProbe, HostReadinessProbeInit, HostReadinessReport,
    HostReadinessStatus, SafeDiagnostic,
};

fn android_absent() -> HostPlatformSetup {
    HostPlatformSetup::new(
        "android-emulator",
        DevicePlatform::Android,
        HostPlatformSetupReason::AndroidSdkNotFound,
    )
}

fn ios_absent() -> HostPlatformSetup {
    HostPlatformSetup::new(
        "ios-simulator",
        DevicePlatform::Ios,
        HostPlatformSetupReason::XcodeNotInstalled,
    )
}

fn ready_ios() -> HostReadinessProbe {
    HostReadinessProbe::new(HostReadinessProbeInit::new(
        "ios-simulator",
        DevicePlatform::Ios,
        HostReadinessStatus::Ready,
        2,
    ))
    .unwrap()
}

fn not_configured(setup: HostPlatformSetup) -> Arc<dyn DeviceDiscoveryProvider> {
    Arc::new(Provider {
        adapter_id: if setup.platform == DevicePlatform::Ios {
            "ios-simulator"
        } else {
            "android-emulator"
        },
        configuration: HostPlatformConfiguration::NotConfigured(setup),
        answer: Ok(Vec::new()),
    })
}

#[tokio::test]
async fn an_absent_toolchain_is_never_a_discovery_diagnostic() {
    let snapshot = DeviceDiscovery::new(vec![
        not_configured(android_absent()),
        Provider::listing("ios-simulator", Vec::new()),
    ])
    .discover()
    .await;

    assert!(snapshot.diagnostics.is_empty());
    assert_eq!(snapshot.not_configured, [android_absent()]);
    assert!(!snapshot.configuration_required);
}

#[test]
fn one_configured_platform_keeps_trail_usable() {
    let report = HostReadinessReport::new(
        vec![
            HostReadinessProbe::not_configured(&android_absent()).unwrap(),
            ready_ios(),
        ],
        Vec::new(),
    );

    assert!(report.can_use_trail);
    assert!(!report.configuration_required);
    let statuses: Vec<_> = report.probes.iter().map(|probe| probe.status).collect();
    assert_eq!(
        statuses,
        [
            HostReadinessStatus::Ready,
            HostReadinessStatus::NotConfigured
        ]
    );
    assert_eq!(
        report.probes[1].diagnostic.as_ref().unwrap().code,
        "host_platform_not_configured"
    );
}

#[tokio::test]
async fn zero_configured_platforms_require_configuration_not_degradation() {
    let report = HostReadinessReport::new(
        vec![
            HostReadinessProbe::not_configured(&android_absent()).unwrap(),
            HostReadinessProbe::not_configured(&ios_absent()).unwrap(),
        ],
        Vec::new(),
    );
    assert!(!report.can_use_trail);
    assert!(report.configuration_required);

    let snapshot = DeviceDiscovery::new(vec![
        not_configured(android_absent()),
        not_configured(ios_absent()),
    ])
    .discover()
    .await;
    assert!(snapshot.configuration_required);
    assert!(snapshot.diagnostics.is_empty());
}

#[tokio::test]
async fn a_configured_platform_that_fails_stays_a_failure() {
    let snapshot = DeviceDiscovery::new(vec![Provider::failing(
        "android-emulator",
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "adb server failed.",
        ),
    )])
    .discover()
    .await;
    assert!(snapshot.not_configured.is_empty());
    let codes: Vec<_> = snapshot
        .diagnostics
        .iter()
        .map(|d| d.code.as_str())
        .collect();
    assert_eq!(codes, ["adapter_discovery_failed"]);
    assert!(!snapshot.configuration_required);

    let report = HostReadinessReport::new(
        vec![
            HostReadinessProbe::unavailable(
                "android-emulator",
                DeviceNamespace::AndroidEmulator,
                SafeDiagnostic::new("host_readiness_probe_failed", "Failed.", Vec::new()),
                None,
                Vec::new(),
            )
            .unwrap(),
            HostReadinessProbe::not_configured(&ios_absent()).unwrap(),
        ],
        Vec::new(),
    );
    assert!(!report.can_use_trail);
    assert!(!report.configuration_required);
}
