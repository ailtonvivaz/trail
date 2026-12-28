//! `trail doctor`.

use crate::support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::{DaemonEnvironment, DevicePairingEnvironment};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    DeviceEnvironment, DevicePlatform, HostPlatformSetupReason, HostReadinessProbe, HostReadinessReport,
    HostReadinessStatus, ReadinessCheck, ReadinessCheckStatus, ResponseMetadata, SafeDiagnostic, TrailProtocolVersion,
};
use trail_mcp::human_input::ADB_SERVER_RESTART_WARNING;

struct Fake {
    harness: Harness,
    report: Option<HostReadinessReport>,
}

fn fake(report: Option<HostReadinessReport>) -> Fake {
    Fake { harness: Harness::new(), report }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        self.harness.record("hostReadiness");
        self.report.clone().ok_or_else(|| TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "No daemon."))
    }
}

#[async_trait]
impl DevicePairingEnvironment for Fake {
    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        self.harness.record("restartADBServer");
        Ok(())
    }
}

fn diagnostic(code: &str, message: &str) -> SafeDiagnostic {
    SafeDiagnostic { code: code.to_owned(), message: message.to_owned(), fields: Vec::new() }
}

fn probe(
    adapter_id: &str,
    platform: DevicePlatform,
    environment: DeviceEnvironment,
    status: HostReadinessStatus,
    available_device_count: i64,
) -> HostReadinessProbe {
    HostReadinessProbe {
        adapter_id: adapter_id.to_owned(),
        platform,
        status,
        available_device_count,
        diagnostic: None,
        setup_reason: None,
        toolchain: None,
        shell_frame_advisories: Vec::new(),
        environment,
        host_checks: Vec::new(),
        physical_devices: Vec::new(),
    }
}

fn report(can_use_trail: bool, probes: Vec<HostReadinessProbe>) -> HostReadinessReport {
    HostReadinessReport {
        can_use_trail,
        configuration_required: !can_use_trail,
        probes,
        poll_exceptions: Vec::new(),
        metadata: ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "doctor".to_owned(),
        },
    }
}

fn doctor_report(can_use_trail: bool) -> HostReadinessReport {
    let mut ios =
        probe("ios-simulator", DevicePlatform::Ios, DeviceEnvironment::Simulator, HostReadinessStatus::Ready, 2);
    if !can_use_trail {
        ios.status = HostReadinessStatus::NotConfigured;
        ios.available_device_count = 0;
        ios.diagnostic = Some(diagnostic("xcode_not_installed", "No Xcode."));
        ios.setup_reason = Some(HostPlatformSetupReason::XcodeNotInstalled);
    }
    let mut android = probe(
        "android-emulator",
        DevicePlatform::Android,
        DeviceEnvironment::Emulator,
        HostReadinessStatus::NotConfigured,
        0,
    );
    android.diagnostic = Some(diagnostic("android_sdk_not_found", "No SDK."));
    android.setup_reason = Some(HostPlatformSetupReason::AndroidSdkNotFound);
    report(can_use_trail, vec![ios, android])
}

#[tokio::test]
async fn doctor_prints_each_platform_and_the_verdict_and_one_ready_platform_passes() {
    let mut fake = fake(Some(doctor_report(true)));
    fake.harness.executable = Some(std::env::current_exe().unwrap());
    assert_eq!(run(&fake, &["doctor"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["hostReadiness"]);
    let output = fake.harness.output();
    for expected in ["iOS: ready (available devices: 2)", "Android", "Ready: iOS\n", "Installations:", "(current)"] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn doctor_names_a_physical_adapter_apart_and_lists_the_host_checks_that_did_not_pass() {
    let emulator =
        probe("android-emulator", DevicePlatform::Android, DeviceEnvironment::Emulator, HostReadinessStatus::Ready, 1);
    let mut physical =
        probe("android-device", DevicePlatform::Android, DeviceEnvironment::Physical, HostReadinessStatus::Blocked, 0);
    physical.diagnostic = Some(diagnostic(
        "physical_device_none_connected",
        "No physical device is connected with USB debugging or over Wi-Fi.",
    ));
    physical.host_checks = vec![
        ReadinessCheck { code: "adb_server".to_owned(), status: ReadinessCheckStatus::Passed, diagnostic: None },
        ReadinessCheck {
            code: "adb_client_match".to_owned(),
            status: ReadinessCheckStatus::Attention,
            diagnostic: Some(diagnostic(
                "adb_server_version_mismatch",
                "The running adb server is not the one this adb belongs to.",
            )),
        },
    ];
    let fake = fake(Some(report(true, vec![emulator, physical])));
    assert_eq!(run(&fake, &["doctor"]).await, 0, "{}", fake.harness.errors());

    let output = fake.harness.output();
    let lines: Vec<&str> = output.lines().collect();
    assert!(lines.contains(&"Android: ready (available devices: 1)"), "{output}");
    assert!(
        lines
            .iter()
            .any(|line| line.starts_with("Android device: ") && line.ends_with("[physical_device_none_connected]")),
        "{output}"
    );
    assert!(
        lines.contains(&"  adb_client_match: attention — The running adb server is not the one this adb belongs to."),
        "{output}"
    );
    assert!(!output.contains("adb_server:"), "{output}");
    assert!(output.contains("Ready: Android\n"), "{output}");
}

#[tokio::test]
async fn doctor_warns_when_the_data_folder_is_the_old_trails() {
    let home = trail_host::paths::user_home().unwrap_or_default();
    for (data_home, warns) in [(Some(home.join(".trail")), true), (Some(home.join("elsewhere")), false), (None, false)]
    {
        let mut fake = fake(Some(doctor_report(true)));
        if let Some(data_home) = &data_home {
            fake.harness = Harness::new().with_variable("TRAIL_HOME", &data_home.to_string_lossy());
        }
        assert_eq!(run(&fake, &["doctor"]).await, 0, "{}", fake.harness.errors());
        let output = fake.harness.output();
        assert_eq!(output.contains("the old Trail's folder"), warns, "{data_home:?}: {output}");
        assert_eq!(output.contains("TRAIL_HOME"), warns, "{data_home:?}: {output}");
    }
}

#[tokio::test]
async fn doctor_json_emits_the_canonical_report_in_one_envelope() {
    let mut fake = fake(Some(doctor_report(true)));
    fake.harness.executable = Some(std::env::current_exe().unwrap());
    assert_eq!(run(&fake, &["doctor", "--json"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.output().lines().count(), 1);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "doctor");
    assert_eq!(envelope["status"], "success");
    assert_eq!(envelope["data"]["canUseTrail"], true);
    assert_eq!(envelope["data"]["probes"].as_array().unwrap().len(), 2);
    let command = &envelope["data"]["commandLink"];
    assert_eq!(command["inventory"]["installations"][0]["current"], true);
    assert_eq!(command["inventory"]["installations"][0]["firstOnPath"], false);
    assert_eq!(fake.harness.calls(), ["hostReadiness"]);
}

#[tokio::test]
async fn doctor_exits_non_zero_after_printing_the_report_when_no_platform_can_run_trail() {
    let json = fake(Some(doctor_report(false)));
    assert_eq!(run(&json, &["doctor", "--json"]).await, 1);
    let envelope = json.harness.json();
    assert_eq!(envelope["status"], "success");
    assert_eq!(envelope["data"]["canUseTrail"], false);

    let human = fake(Some(doctor_report(false)));
    assert_eq!(run(&human, &["doctor"]).await, 1);
    let output = human.harness.output();
    let verdict = format!("Not ready: no platform can run Trail on {}.\n", trail_base::THIS_HOST);
    assert!(output.contains(&verdict), "{output}");
}

#[tokio::test]
async fn doctor_fix_without_confirm_prints_the_warning_asks_for_confirm_and_restarts_nothing() {
    let fake = fake(Some(doctor_report(true)));
    assert_eq!(run(&fake, &["doctor", "--fix", "adb-server"]).await, 1);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    let errors = fake.harness.errors();
    assert!(errors.contains(ADB_SERVER_RESTART_WARNING), "{errors}");
    assert!(errors.contains("--confirm"), "{errors}");
}

#[tokio::test]
async fn doctor_fix_with_confirm_restarts_the_server_then_runs_the_normal_doctor() {
    let fake = fake(Some(doctor_report(true)));
    let arguments = ["doctor", "--fix", "adb-server", "--confirm"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["restartADBServer", "hostReadiness"]);
    let output = fake.harness.output();
    assert!(output.contains("Ready: iOS\n"), "{output}");
}

#[tokio::test]
async fn doctor_fix_takes_only_adb_server_and_confirm_needs_fix() {
    let fake = fake(Some(doctor_report(true)));
    assert_ne!(run(&fake, &["doctor", "--fix", "other"]).await, 0);
    assert_ne!(run(&fake, &["doctor", "--confirm"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn doctor_fails_with_the_error_envelope_when_the_daemon_cannot_answer() {
    let fake = fake(None);
    assert_eq!(run(&fake, &["doctor", "--json"]).await, 1);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "doctor");
    assert_ne!(envelope["status"], "success");
    assert_eq!(envelope.get("data"), None);
}
