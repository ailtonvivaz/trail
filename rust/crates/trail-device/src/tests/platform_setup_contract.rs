use serde::Serialize;
use serde::de::DeserializeOwned;
use time::OffsetDateTime;
use trail_base::{DevicePlatform, TrailErrorCode};

use crate::{
    HostDiskSpace, PlatformDeviceFact, PlatformSetupBlock, PlatformSetupEntry,
    PlatformSetupFailureClass, PlatformSetupJobState, PlatformSetupLicense, PlatformSetupOutcome,
    PlatformSetupPhase, PlatformSetupProgress, PlatformSetupReason, PlatformSetupRunInput,
    PlatformSetupSnapshot, PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
    PlatformSystemFact, PlatformToolchainFact,
};

fn round_trip<T: Serialize + DeserializeOwned>(value: &T) -> T {
    serde_json::from_str(&serde_json::to_string(value).unwrap()).unwrap()
}

fn date() -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap()
}

fn job() -> PlatformSetupJobState {
    use PlatformSetupStepKind as Kind;
    PlatformSetupJobState::new(
        "01J0000000000000000000000A",
        DevicePlatform::Ios,
        vec![Kind::Download, Kind::Install, Kind::CreateDevice],
        PlatformSetupPhase::Downloading,
        date(),
        date(),
    )
}

#[test]
fn a_full_snapshot_survives_a_round_trip() {
    let mut job = job();
    job.outcome = Some(PlatformSetupOutcome::Failed {
        class: PlatformSetupFailureClass::Network,
    });
    job.bytes_done = Some(3_200_000_000);
    job.bytes_total = Some(8_321_588_736);
    job.bytes_per_second = Some(12_500_000.5);
    job.consecutive_failures = 2;
    job.step_index = Some(1);
    job.resumable = true;
    job.bytes_resumed_from = Some(1_000_000);

    let mut entry = PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::NeedsAction);
    entry.reason = Some(PlatformSetupReason::RuntimeMissing);
    entry.toolchain = Some(PlatformToolchainFact::new(
        "Xcode",
        "27.2",
        Some("/Applications/Xcode.app".into()),
    ));
    entry.system = Some(PlatformSystemFact {
        name: "iOS".into(),
        version: "27.2".into(),
        build: Some("24B114".into()),
        installed: false,
    });
    entry.device = Some(PlatformDeviceFact {
        name: "iPhone 18 Pro".into(),
        model_id: Some("id".into()),
        exists: false,
    });
    let mut download = PlatformSetupStep::new(PlatformSetupStepKind::Download);
    download.download_bytes = Some(8_321_588_736);
    download.peak_disk_bytes = Some(18_643_177_472);
    download.blocked_by = Some(PlatformSetupBlock::InsufficientDisk {
        need_bytes: 18_643_177_472,
        free_bytes: 14_000_000_000,
    });
    let mut create = PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice);
    create.blocked_by = Some(PlatformSetupBlock::Toolchain {
        reason: PlatformSetupReason::XcodeUnsupported,
    });
    let mut install = PlatformSetupStep::new(PlatformSetupStepKind::Install);
    install.blocked_by = Some(PlatformSetupBlock::DeviceInUse {
        device_id: "emulator-5554".into(),
    });
    install.component = Some("platform-tools".into());
    entry.plan = vec![download, create, install];
    entry.job = Some(job);
    entry.licenses = vec![
        PlatformSetupLicense {
            id: "android-sdk-license".into(),
            accepted: false,
        },
        PlatformSetupLicense {
            id: "other".into(),
            accepted: true,
        },
    ];
    let snapshot = PlatformSetupSnapshot {
        platforms: vec![entry],
        disk: HostDiskSpace {
            free_bytes: 14_000_000_000,
            volume: "/".into(),
        },
    };
    assert_eq!(round_trip(&snapshot), snapshot);
}

#[test]
fn every_outcome_round_trips() {
    let mut outcomes = vec![
        PlatformSetupOutcome::Succeeded {},
        PlatformSetupOutcome::Cancelled {},
        PlatformSetupOutcome::Interrupted {},
    ];
    outcomes.extend(
        PlatformSetupFailureClass::ALL
            .iter()
            .map(|&class| PlatformSetupOutcome::Failed { class }),
    );
    for outcome in outcomes {
        assert_eq!(round_trip(&outcome), outcome);
    }
    let failed = PlatformSetupOutcome::Failed {
        class: PlatformSetupFailureClass::Disk,
    };
    assert_eq!(
        serde_json::to_string(&failed).unwrap(),
        r#"{"failed":{"_0":"disk"}}"#
    );
}

#[test]
fn raw_values_are_stable_snake_case_codes() {
    let reasons: Vec<_> = PlatformSetupReason::ALL
        .iter()
        .map(|reason| reason.as_str())
        .collect();
    assert_eq!(
        reasons,
        [
            "xcode_not_installed",
            "xcode_unsupported",
            "xcode_needs_first_launch",
            "macos_unsupported",
            "runtime_missing",
            "device_missing",
            "tools_missing",
            "tools_outdated",
        ]
    );
    assert_eq!(PlatformSetupFailureClass::Integrity.as_str(), "integrity");
    let kinds: Vec<_> = PlatformSetupStepKind::ALL
        .iter()
        .map(|kind| kind.as_str())
        .collect();
    assert_eq!(kinds, ["download", "install", "create_device"]);
    assert_eq!(
        PlatformSetupPhase::WaitingNetwork.as_str(),
        "waiting_network"
    );
    assert_eq!(PlatformSetupStatus::NeedsAction.as_str(), "needs_action");
}

#[test]
fn optional_fields_default_to_absent() {
    let job = job();
    assert!(job.step_index.is_none() && !job.resumable && job.bytes_resumed_from.is_none());
    assert!(
        PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::Ready)
            .licenses
            .is_empty()
    );
    assert!(
        PlatformSetupStep::new(PlatformSetupStepKind::Download)
            .component
            .is_none()
    );
    let input = PlatformSetupRunInput::default();
    assert!(
        input.accepted_licenses.is_empty()
            && input.system_version.is_none()
            && input.component.is_none()
    );
    assert!(
        PlatformSetupProgress::new(PlatformSetupPhase::Downloading)
            .resumed_from_bytes
            .is_none()
    );
    assert_eq!(TrailErrorCode::LicenseRequired.as_str(), "license_required");
}
