//! Platform setup and host configuration on the wire: every reason, step, phase, outcome and block,
//! and what a platform without its toolchain looks like.

use serde_json::{Value, json};
use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_base::DeviceNamespace;
use trail_device::{
    DeviceDiscoverySnapshot, DevicePlatform, HostDiskSpace, HostPlatformSetup, HostPlatformSetupReason,
    HostReadinessProbe, HostReadinessReport, PlatformComponentFact, PlatformDeviceFact, PlatformSetupBlock,
    PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupJobState, PlatformSetupLicense, PlatformSetupOutcome,
    PlatformSetupPhase, PlatformSetupReason, PlatformSetupSnapshot, PlatformSetupStatus, PlatformSetupStep,
    PlatformSetupStepKind, PlatformSystemFact, PlatformToolchainFact, ReadinessCheck, ReadinessCheckStatus,
    SafeDiagnostic,
};
use trail_wire::DeviceListContext;

fn at(milliseconds: i128) -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp_nanos(milliseconds * 1_000_000).unwrap()
}

fn job(id: String, platform: DevicePlatform, steps: &[PlatformSetupStepKind]) -> PlatformSetupJobState {
    PlatformSetupJobState::new(
        id,
        platform,
        steps.to_vec(),
        PlatformSetupPhase::Preparing,
        at(1_800_000_000_250),
        at(1_800_000_060_500),
    )
}

/// One job per phase, then one per way a job ends.
fn jobs() -> Vec<PlatformSetupJobState> {
    let mut jobs = Vec::new();
    for &phase in PlatformSetupPhase::ALL {
        let mut running = job(format!("job-{}", phase.as_str()), DevicePlatform::Ios, PlatformSetupStepKind::ALL);
        running.phase = phase;
        running.bytes_done = Some(10);
        running.bytes_total = Some(100);
        running.bytes_per_second = Some(2.5);
        running.consecutive_failures = 1;
        running.step_index = Some(1);
        running.resumable = true;
        running.bytes_resumed_from = Some(4_000);
        running.component = Some("app-instance".to_owned());
        jobs.push(running);
    }
    let mut outcomes = vec![
        PlatformSetupOutcome::Succeeded {},
        PlatformSetupOutcome::Cancelled {},
        PlatformSetupOutcome::Interrupted {},
    ];
    outcomes.extend(PlatformSetupFailureClass::ALL.iter().map(|&class| PlatformSetupOutcome::Failed { class }));
    for (index, outcome) in outcomes.into_iter().enumerate() {
        let mut ended = job(format!("done-{index}"), DevicePlatform::Android, &[PlatformSetupStepKind::Download]);
        ended.outcome = Some(outcome);
        jobs.push(ended);
    }
    jobs
}

fn step(kind: PlatformSetupStepKind, blocked_by: Option<PlatformSetupBlock>) -> PlatformSetupStep {
    let mut step = PlatformSetupStep::new(kind);
    step.blocked_by = blocked_by;
    step
}

fn entry(index: usize, reason: PlatformSetupReason, job: PlatformSetupJobState) -> PlatformSetupEntry {
    let platform = if index.is_multiple_of(2) { DevicePlatform::Ios } else { DevicePlatform::Android };
    let status = PlatformSetupStatus::ALL[index % PlatformSetupStatus::ALL.len()];
    let mut entry = PlatformSetupEntry::new(platform, status);
    entry.reason = Some(reason);
    entry.toolchain = Some(PlatformToolchainFact::new("Xcode", "27.2", Some("/Applications/Xcode.app".to_owned())));
    entry.system = Some(PlatformSystemFact {
        name: "iOS".to_owned(),
        version: "27.2".to_owned(),
        build: Some("24B114".to_owned()),
        installed: false,
    });
    entry.device = Some(PlatformDeviceFact {
        name: "iPhone 18 Pro".to_owned(),
        model_id: Some("com.apple.CoreSimulator.X".to_owned()),
        exists: false,
    });
    let mut download = step(
        PlatformSetupStepKind::Download,
        Some(PlatformSetupBlock::InsufficientDisk { need_bytes: 11_900_000_000, free_bytes: 9_000_000_000 }),
    );
    download.download_bytes = Some(9_000_000_000);
    download.peak_disk_bytes = Some(11_900_000_000);
    let mut in_use = step(
        PlatformSetupStepKind::Install,
        Some(PlatformSetupBlock::DeviceInUse { device_id: "emulator-5554".to_owned() }),
    );
    in_use.component = Some("platform-tools".to_owned());
    entry.plan = vec![
        download,
        step(PlatformSetupStepKind::Install, Some(PlatformSetupBlock::Toolchain { reason })),
        step(PlatformSetupStepKind::CreateDevice, None),
        in_use,
    ];
    let mut of_component = job.clone();
    of_component.component = Some("app-instance".to_owned());
    entry.component_jobs = vec![of_component];
    entry.job = Some(job);
    entry.licenses =
        vec![PlatformSetupLicense { id: "android-sdk-license".to_owned(), accepted: index.is_multiple_of(2) }];
    entry.components = vec![
        PlatformComponentFact {
            id: "platform-tools".to_owned(),
            installed: true,
            version: Some("37.0.1".to_owned()),
            path: Some("/opt/homebrew/bin/adb".to_owned()),
            distribution: None,
        },
        PlatformComponentFact {
            id: "emulator".to_owned(),
            installed: false,
            version: None,
            path: None,
            distribution: None,
        },
        PlatformComponentFact {
            id: "app-instance".to_owned(),
            installed: false,
            version: None,
            path: None,
            distribution: Some(trail_device::PlatformComponentDistribution {
                version: "1.0".into(),
                source: "https://example.com/package".into(),
                license_id: "terms".into(),
                download_bytes: 5_000_000_000,
                managed: false,
            }),
        },
    ];
    entry
}

#[test]
fn every_reason_step_phase_outcome_and_block_reaches_the_wire_and_survives_json() {
    let jobs = jobs();
    let mut entries: Vec<PlatformSetupEntry> = PlatformSetupReason::ALL
        .iter()
        .enumerate()
        .map(|(index, &reason)| entry(index, reason, jobs[index % jobs.len()].clone()))
        .collect();
    entries.push(PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::Ready));
    let count = entries.len();
    let snapshot = PlatformSetupSnapshot {
        platforms: entries,
        disk: HostDiskSpace { free_bytes: 123_456_789_012, volume: "/".to_owned() },
    };

    let response = trail_wire::platform_setup_response(&snapshot, "c", ProtocolVersion::CURRENT);
    let wire = serde_json::to_value(&response).unwrap();
    let platforms = wire["platforms"].as_array().unwrap();
    assert_eq!(platforms.len(), count);
    assert_eq!(wire["disk"]["freeBytes"], 123_456_789_012_i64);
    for (platform, reason) in platforms.iter().zip(PlatformSetupReason::ALL) {
        assert_eq!(platform["reason"], reason.as_str());
        assert_eq!(platform["plan"][1]["blockedBy"]["reason"], reason.as_str());
    }
    let first = &platforms[0];
    assert_eq!(first["plan"][0]["blockedBy"]["kind"], "insufficient_disk");
    assert_eq!(first["plan"][0]["blockedBy"]["needBytes"], 11_900_000_000_i64);
    assert_eq!(first["plan"][1]["blockedBy"]["kind"], "toolchain");
    assert_eq!(first["plan"][3]["blockedBy"]["kind"], "device_in_use");
    assert_eq!(first["plan"][3]["blockedBy"]["deviceId"], "emulator-5554");
    assert_eq!(first["plan"][3]["component"], "platform-tools");
    assert!(first["plan"][0].get("component").is_none_or(Value::is_null));
    assert_eq!(first["componentJobs"][0]["component"], "app-instance");
    assert_eq!(first["componentJobs"][0]["id"], first["job"]["id"]);
    assert_eq!(first["licenses"], json!([{ "id": "android-sdk-license", "accepted": true }]));
    // Only the optional package advertises a distribution.
    assert_eq!(
        first["components"],
        json!([
            { "id": "platform-tools", "installed": true, "version": "37.0.1", "path": "/opt/homebrew/bin/adb" },
            { "id": "emulator", "installed": false },
            { "id": "app-instance", "installed": false, "distribution": {
                "version": "1.0", "source": "https://example.com/package", "licenseId": "terms",
                "downloadBytes": 5_000_000_000_i64, "managed": false
            }},
        ])
    );
    let last = &platforms[count - 1];
    assert!(last.get("reason").is_none_or(Value::is_null));
    assert_eq!(last["licenses"], json!([]));
    assert_eq!(last["components"], json!([]));

    // Every job the mapping can produce reads back as the contract's schema.
    let decoded: trail_api::PlatformSetupResponse = serde_json::from_value(wire.clone()).unwrap();
    assert_eq!(serde_json::to_value(&decoded).unwrap(), wire);

    for job in &jobs {
        let mapped = serde_json::to_value(trail_wire::platform_setup_job(job)).unwrap();
        let absent = |name: &str| mapped.get(name).is_none_or(Value::is_null);
        assert_eq!(mapped["id"], job.id.as_str());
        assert_eq!(mapped["phase"], job.phase.as_str());
        assert_eq!(mapped["startedAtMilliseconds"], 1_800_000_000_250_i64);
        assert_eq!(mapped["updatedAtMilliseconds"], 1_800_000_060_500_i64);
        assert_eq!(mapped["resumable"], job.resumable);
        assert_eq!(mapped.get("stepIndex").and_then(Value::as_i64), job.step_index);
        assert_eq!(mapped.get("bytesResumedFrom").and_then(Value::as_i64), job.bytes_resumed_from);
        assert_eq!(mapped.get("component").and_then(Value::as_str), job.component.as_deref());
        let (outcome, class) = match job.outcome {
            None => (None, None),
            Some(PlatformSetupOutcome::Succeeded {}) => (Some("succeeded"), None),
            Some(PlatformSetupOutcome::Cancelled {}) => (Some("cancelled"), None),
            Some(PlatformSetupOutcome::Interrupted {}) => (Some("interrupted"), None),
            Some(PlatformSetupOutcome::Failed { class }) => (Some("failed"), Some(class.as_str())),
        };
        match outcome {
            Some(outcome) => assert_eq!(mapped["outcome"], outcome),
            None => assert!(absent("outcome")),
        }
        match class {
            Some(class) => assert_eq!(mapped["failureClass"], class),
            None => assert!(absent("failureClass")),
        }
    }
}

fn android_absent() -> HostPlatformSetup {
    HostPlatformSetup::new("android-emulator", DevicePlatform::Android, HostPlatformSetupReason::AndroidSdkNotFound)
}

#[test]
fn a_platform_that_is_not_configured_reaches_the_device_list_without_a_diagnostic() {
    let mut snapshot = DeviceDiscoverySnapshot::new(Vec::new(), Vec::new());
    snapshot.not_configured = vec![android_absent()];
    let context = DeviceListContext { screen_readers: None, holders: None, stopping: None, usage: None };

    let list = trail_wire::device_list(&snapshot, &context, "c", ProtocolVersion::CURRENT).unwrap();
    let wire = serde_json::to_value(&list).unwrap();

    assert_eq!(wire["diagnostics"], json!([]));
    assert_eq!(wire["notConfigured"].as_array().unwrap().len(), 1);
    assert_eq!(wire["notConfigured"][0]["reason"], "android_sdk_not_found");
}

#[test]
fn the_physical_doctor_fields_cross_the_wire() {
    let diagnostic =
        SafeDiagnostic::new("adb_server_unavailable", "The adb server is not running on port 5037.", Vec::new());
    let blocked = ReadinessCheck::new("adb_server", ReadinessCheckStatus::Blocked, Some(diagnostic.clone())).unwrap();
    let probe = HostReadinessProbe::unavailable(
        "android-device",
        DeviceNamespace::AndroidDevice,
        diagnostic,
        None,
        vec![blocked],
    )
    .unwrap();
    let report = HostReadinessReport::new(vec![probe], Vec::new());

    let wire = serde_json::to_value(trail_wire::host_readiness(&report, "c", ProtocolVersion::CURRENT)).unwrap();

    let probe = &wire["probes"][0];
    assert_eq!(probe["environment"], "physical");
    assert_eq!(probe["hostChecks"].as_array().unwrap().len(), 1);
    assert_eq!(probe["hostChecks"][0]["code"], "adb_server");
    assert_eq!(probe["hostChecks"][0]["status"], "blocked");
    assert!(probe.get("physicalDevices").is_none_or(Value::is_null));
}
