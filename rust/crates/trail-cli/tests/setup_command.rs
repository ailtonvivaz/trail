//! `trail setup`: its text, its operations and how it follows a started job.

use crate::support;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::{Value, json};
use support::{Harness, locked, run};
use trail_api as api;
use trail_cli::environment::{DaemonEnvironment, Events, ObservationEnvironment};
use trail_client::{
    TrailClientError, TrailClientErrorCode, TrailClientResult, TrailObserved, TrailProgress, TrailProgressReporter,
};
use trail_client_models::{
    DevicePlatform, Timestamp, TrailComponentDistribution, TrailPlatformComponent, TrailPlatformSetupBlock,
    TrailPlatformSetupDevice, TrailPlatformSetupDisk, TrailPlatformSetupEntry, TrailPlatformSetupFailureClass,
    TrailPlatformSetupJob, TrailPlatformSetupLicense, TrailPlatformSetupLicenseText, TrailPlatformSetupOutcome,
    TrailPlatformSetupPhase, TrailPlatformSetupReason, TrailPlatformSetupSnapshot, TrailPlatformSetupStatus,
    TrailPlatformSetupStep, TrailPlatformSetupStepKind, TrailPlatformSystem, TrailPlatformToolchain,
    TrailProtocolVersion,
};

const FREE_DISK: &str = "Free disk space: 120 GB on Macintosh HD";
const DOWNLOAD_SIZE: &str = " (8.3 GB download, needs 12 GB free at peak)";

fn disk() -> TrailPlatformSetupDisk {
    TrailPlatformSetupDisk { free_bytes: 120_000_000_000, volume: "Macintosh HD".to_owned() }
}

fn toolchain(version: &str) -> TrailPlatformToolchain {
    TrailPlatformToolchain { name: "Xcode".to_owned(), version: version.to_owned(), path: None, minimum_version: None }
}

fn system(installed: bool) -> TrailPlatformSystem {
    TrailPlatformSystem { name: "iOS".to_owned(), version: "27.2".to_owned(), build: None, installed }
}

fn device(exists: bool) -> TrailPlatformSetupDevice {
    TrailPlatformSetupDevice { name: "iPhone 18 Pro".to_owned(), model_id: None, exists }
}

/// An iOS entry with the runtime and the simulator still missing.
fn entry(status: TrailPlatformSetupStatus, reason: Option<TrailPlatformSetupReason>) -> TrailPlatformSetupEntry {
    TrailPlatformSetupEntry {
        platform: DevicePlatform::Ios,
        status,
        reason,
        toolchain: Some(toolchain("27.2")),
        system: Some(system(false)),
        device: Some(device(false)),
        plan: Vec::new(),
        job: None,
        component_jobs: Vec::new(),
        licenses: Vec::new(),
        catalog: None,
        components: Vec::new(),
    }
}

/// An entry that reports no toolchain, system or device.
fn bare_entry(
    platform: DevicePlatform,
    status: TrailPlatformSetupStatus,
    reason: Option<TrailPlatformSetupReason>,
) -> TrailPlatformSetupEntry {
    TrailPlatformSetupEntry { platform, toolchain: None, system: None, device: None, ..entry(status, reason) }
}

fn step(kind: TrailPlatformSetupStepKind) -> TrailPlatformSetupStep {
    TrailPlatformSetupStep { kind, download_bytes: None, peak_disk_bytes: None, blocked_by: None, component: None }
}

fn download_step() -> TrailPlatformSetupStep {
    TrailPlatformSetupStep {
        download_bytes: Some(8_300_000_000),
        peak_disk_bytes: Some(12_000_000_000),
        ..step(TrailPlatformSetupStepKind::Download)
    }
}

fn download_plan() -> Vec<TrailPlatformSetupStep> {
    vec![download_step(), step(TrailPlatformSetupStepKind::Install), step(TrailPlatformSetupStepKind::CreateDevice)]
}

fn job(phase: TrailPlatformSetupPhase) -> TrailPlatformSetupJob {
    TrailPlatformSetupJob {
        id: "job-1".to_owned(),
        platform: DevicePlatform::Ios,
        steps: vec![
            TrailPlatformSetupStepKind::Download,
            TrailPlatformSetupStepKind::Install,
            TrailPlatformSetupStepKind::CreateDevice,
        ],
        phase,
        outcome: None,
        bytes_done: None,
        bytes_total: None,
        bytes_per_second: None,
        consecutive_failures: 0,
        started_at: Timestamp::from_unix_seconds(0).unwrap(),
        updated_at: Timestamp::from_unix_seconds(1).unwrap(),
        step_index: None,
        resumable: false,
        bytes_resumed_from: None,
        component: None,
    }
}

fn downloading(done: i64, total: i64, rate: Option<f64>) -> TrailPlatformSetupJob {
    TrailPlatformSetupJob {
        bytes_done: Some(done),
        bytes_total: Some(total),
        bytes_per_second: rate,
        ..job(TrailPlatformSetupPhase::Downloading)
    }
}

fn snapshot(platforms: Vec<TrailPlatformSetupEntry>) -> TrailPlatformSetupSnapshot {
    TrailPlatformSetupSnapshot { platforms, disk: disk() }
}

fn missing() -> TrailPlatformSetupSnapshot {
    let mut entry = entry(TrailPlatformSetupStatus::NeedsAction, Some(TrailPlatformSetupReason::RuntimeMissing));
    entry.plan = download_plan();
    snapshot(vec![entry])
}

struct SetupBackend {
    harness: Harness,
    snapshot: TrailPlatformSetupSnapshot,
    starts: Mutex<Vec<String>>,
    removals: Mutex<Vec<(DevicePlatform, String, bool)>>,
    cancels: Mutex<Vec<(api::DevicePlatform, Option<String>)>>,
    /// What the `platformSetup` topic yields.
    observed: Vec<api::PlatformSetupResponse>,
    /// Whether the topic stays open after its values, as a running job keeps it.
    open: bool,
}

impl SetupBackend {
    fn new(snapshot: TrailPlatformSetupSnapshot) -> Self {
        Self {
            harness: Harness::new(),
            snapshot,
            starts: Mutex::default(),
            removals: Mutex::default(),
            cancels: Mutex::default(),
            observed: Vec::new(),
            open: false,
        }
    }

    fn observing(observed: Vec<api::PlatformSetupResponse>) -> Self {
        let mut backend = Self::new(missing());
        backend.observed = observed;
        backend
    }

    fn starts(&self) -> Vec<String> {
        locked(&self.starts).clone()
    }
}

#[async_trait]
impl DaemonEnvironment for SetupBackend {
    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Ok(self.snapshot.clone())
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Ok(self.snapshot.clone())
    }

    async fn start_platform_setup(
        &self,
        platform: api::DevicePlatform,
        confirm: bool,
        build: Option<&str>,
        model: Option<&str>,
        accepted_licenses: &[String],
        system_version: Option<&str>,
        _device_name: Option<&str>,
        components: &[String],
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        // As the daemon decides: licenses first, then confirmation.
        let wanted = if platform == api::DevicePlatform::Ios { DevicePlatform::Ios } else { DevicePlatform::Android };
        let pending: Vec<String> = self
            .snapshot
            .platforms
            .iter()
            .find(|entry| entry.platform == wanted)
            .map(|entry| entry.licenses.clone())
            .unwrap_or_default()
            .into_iter()
            .filter(|license| !license.accepted && !accepted_licenses.contains(&license.id))
            .map(|license| license.id)
            .collect();
        if !pending.is_empty() {
            return Err(TrailClientError::new(TrailClientErrorCode::LicenseRequired, "Licenses must be accepted.")
                .detail("licenses", pending.join(",")));
        }
        if !confirm {
            return Err(TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, "Confirmation is required.")
                .detail("effect", "platform.setup")
                .detail("summary", "Setting up iOS downloads 8.3 GB and needs 12 GB free while installing."));
        }
        locked(&self.starts).push(format!(
            "{} {} {} {} {} {}",
            wanted.as_str(),
            build.unwrap_or("-"),
            model.unwrap_or("-"),
            accepted_licenses.join(","),
            system_version.unwrap_or("-"),
            components.join(",")
        ));
        Ok(job(TrailPlatformSetupPhase::Downloading))
    }

    async fn remove_platform_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        locked(&self.removals).push((platform, component, confirm));
        if !confirm {
            return Err(TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, "Confirmation is required."));
        }
        Ok(TrailPlatformSetupJob {
            platform,
            steps: vec![TrailPlatformSetupStepKind::Remove],
            ..job(TrailPlatformSetupPhase::Preparing)
        })
    }

    async fn platform_setup_license(
        &self,
        _platform: api::DevicePlatform,
        id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        Ok(TrailPlatformSetupLicenseText { id: id.to_owned(), text: format!("License {id} text") })
    }

    async fn cancel_platform_setup(
        &self,
        platform: api::DevicePlatform,
        component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        locked(&self.cancels).push((platform, component));
        Ok(Some(job(TrailPlatformSetupPhase::Cancelling)))
    }
}

impl ObservationEnvironment for SetupBackend {
    fn platform_setup(&self) -> Events<TrailObserved<api::PlatformSetupResponse>> {
        let values: Vec<_> = self
            .observed
            .iter()
            .cloned()
            .zip(1u64..)
            .map(|(value, revision)| Ok(TrailObserved::Value { value, revision }))
            .collect();
        let stream = futures_util::stream::iter(values);
        if self.open { stream.chain(futures_util::stream::pending()).boxed() } else { stream.boxed() }
    }
}

command_environment!(SetupBackend);
unused_families!(SetupBackend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ScreenReaderEnvironment, RegionalEnvironment,
    DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

/// What `trail setup` prints for `snapshot`, line by line.
async fn status_lines(snapshot: TrailPlatformSetupSnapshot) -> Vec<String> {
    let backend = SetupBackend::new(snapshot);
    assert_eq!(run(&backend, &["setup"]).await, 0, "{}", backend.harness.errors());
    backend.harness.output().lines().map(str::to_owned).collect()
}

/// The first line of `trail setup` for one entry, without the platform column.
async fn state_line(entry: TrailPlatformSetupEntry) -> String {
    let lines = status_lines(snapshot(vec![entry])).await;
    lines[0].strip_prefix("iOS     ").unwrap().to_owned()
}

#[tokio::test]
async fn every_state_of_the_table_reads_as_the_spec_says() {
    use TrailPlatformSetupReason as Reason;
    use TrailPlatformSetupStatus as Status;

    assert_eq!(state_line(entry(Status::Checking, None)).await, "Checking…");

    let mut ready = entry(Status::Ready, None);
    ready.system = Some(system(true));
    ready.device = Some(device(true));
    assert_eq!(state_line(ready).await, "Xcode 27.2 · iPhone 18 Pro, iOS 27.2");

    let mut no_xcode = entry(Status::NeedsAction, Some(Reason::XcodeNotInstalled));
    no_xcode.toolchain = None;
    assert_eq!(state_line(no_xcode).await, "Needs Xcode from the App Store.");

    let mut old = entry(Status::Unsupported, Some(Reason::XcodeUnsupported));
    old.toolchain = Some(toolchain("26.4"));
    assert_eq!(state_line(old).await, "Xcode 26.4 found. Trail needs Xcode 27.");

    let first_launch = entry(Status::NeedsAction, Some(Reason::XcodeNeedsFirstLaunch));
    assert_eq!(state_line(first_launch).await, "Xcode 27.2 needs to finish its setup.");

    let mut runtime = entry(Status::NeedsAction, Some(Reason::RuntimeMissing));
    runtime.plan = download_plan();
    assert_eq!(state_line(runtime).await, format!("Xcode 27.2 · iOS 27.2 Simulator not installed{DOWNLOAD_SIZE}"));

    let mut full = entry(Status::NeedsAction, Some(Reason::RuntimeMissing));
    full.plan = vec![TrailPlatformSetupStep {
        blocked_by: Some(TrailPlatformSetupBlock::InsufficientDisk {
            need_bytes: 12_000_000_000,
            free_bytes: 9_000_000_000,
        }),
        ..download_step()
    }];
    assert_eq!(state_line(full).await, format!("Needs 12 GB free during install. 9 GB free.{DOWNLOAD_SIZE}"));

    let no_device = entry(Status::NeedsAction, Some(Reason::DeviceMissing));
    assert_eq!(state_line(no_device).await, "iOS 27.2 · Creates an iPhone 18 Pro");
}

async fn job_line(job: TrailPlatformSetupJob) -> String {
    let mut entry = entry(TrailPlatformSetupStatus::NeedsAction, Some(TrailPlatformSetupReason::RuntimeMissing));
    entry.job = Some(job);
    state_line(entry).await
}

#[tokio::test]
async fn a_running_job_reads_by_phase_with_an_eta_only_at_a_steady_rate() {
    use TrailPlatformSetupPhase as Phase;

    assert_eq!(job_line(job(Phase::Preparing)).await, "Contacting Apple…");
    assert_eq!(job_line(downloading(3_200_000_000, 8_300_000_000, None)).await, "3.2 of 8.3 GB · Estimating…");
    assert_eq!(job_line(downloading(3_200_000_000, 8_300_000_000, Some(14_000_000.0))).await, "3.2 of 8.3 GB · 6 min");
    assert_eq!(job_line(job(Phase::WaitingNetwork)).await, "Waiting for network.");
    assert_eq!(job_line(job(Phase::Stalled)).await, "Taking longer than usual.");
    assert_eq!(job_line(job(Phase::Installing)).await, "Installing…");
    assert_eq!(job_line(job(Phase::Creating)).await, "Creating iPhone 18 Pro…");
    assert_eq!(job_line(job(Phase::Cancelling)).await, "Cancelling…");
}

fn failed(class: TrailPlatformSetupFailureClass, failures: i64) -> TrailPlatformSetupJob {
    TrailPlatformSetupJob {
        outcome: Some(TrailPlatformSetupOutcome::Failed { class }),
        consecutive_failures: failures,
        ..job(TrailPlatformSetupPhase::Downloading)
    }
}

#[tokio::test]
async fn failures_say_the_class_and_the_second_one_in_a_row_adds_the_xcode_way() {
    use TrailPlatformSetupFailureClass as Failure;

    assert_eq!(job_line(failed(Failure::Network, 1)).await, "The download stopped: the connection dropped.");
    assert_eq!(job_line(failed(Failure::Server, 1)).await, "Apple's server returned an error.");
    assert_eq!(job_line(failed(Failure::Timeout, 1)).await, "Apple's server didn't respond.");
    assert_eq!(job_line(failed(Failure::Disk, 1)).await, "Not enough space to install.");
    assert_eq!(
        job_line(failed(Failure::Network, 2)).await,
        "The download stopped: the connection dropped. You can also get it in Xcode › Settings › Components."
    );
    let mut interrupted = job(TrailPlatformSetupPhase::Downloading);
    interrupted.outcome = Some(TrailPlatformSetupOutcome::Interrupted {});
    assert_eq!(job_line(interrupted).await, "Stopped when Trail quit. Starts over.");
}

#[tokio::test]
async fn the_snapshot_prints_one_line_per_platform_and_the_free_disk() {
    let lines = status_lines(missing()).await;

    assert_eq!(lines.len(), 2);
    assert!(lines[0].starts_with("iOS     "));
    assert!(lines[0].contains("8.3 GB download, needs 12 GB free at peak"));
    assert_eq!(lines[1], FREE_DISK);
}

#[tokio::test]
async fn the_snapshot_lists_each_component_with_its_version_and_path_from_the_same_document() {
    let component = |id: &str, installed: bool, version: Option<&str>, path: Option<&str>| TrailPlatformComponent {
        id: id.to_owned(),
        installed,
        version: version.map(str::to_owned),
        path: path.map(str::to_owned),
        distribution: None,
    };
    let mut android = bare_entry(
        DevicePlatform::Android,
        TrailPlatformSetupStatus::NeedsAction,
        Some(TrailPlatformSetupReason::ToolsMissing),
    );
    android.components = vec![
        component("platform-tools", true, Some("37.0.1"), Some("/opt/homebrew/bin/adb")),
        component("emulator", false, None, None),
    ];

    let lines = status_lines(snapshot(vec![android])).await;

    assert!(lines.contains(&"Android platform-tools  37.0.1 · /opt/homebrew/bin/adb".to_owned()));
    assert!(lines.contains(&"Android emulator  not installed".to_owned()));
    assert_eq!(lines.last().map(String::as_str), Some(FREE_DISK));

    let mut bare = bare_entry(DevicePlatform::Ios, TrailPlatformSetupStatus::Ready, None);
    bare.components = vec![component("runtime", true, None, None)];
    assert_eq!(status_lines(snapshot(vec![bare])).await, ["iOS     Ready.", "iOS runtime  installed", FREE_DISK]);
}

#[tokio::test]
async fn an_optional_download_names_its_source_and_license_without_changing_readiness() {
    let mut android = bare_entry(DevicePlatform::Android, TrailPlatformSetupStatus::Ready, None);
    android.components.push(TrailPlatformComponent {
        id: "app-instance".to_owned(),
        installed: false,
        version: None,
        path: None,
        distribution: Some(TrailComponentDistribution {
            version: "1.2".to_owned(),
            download_bytes: 320_000_000,
            source: "https://example.com/package".to_owned(),
            license_id: "terms".to_owned(),
            managed: false,
        }),
    });
    assert_eq!(
        status_lines(snapshot(vec![android])).await,
        [
            "Android Ready.",
            "Android app-instance  not installed · 1.2 (320 MB download) from https://example.com/package · read with `trail setup license android terms`",
            FREE_DISK,
        ]
    );
}

#[tokio::test]
async fn an_unusable_copy_of_an_engine_says_whether_it_is_old_or_damaged() {
    for (version, expected) in
        [("1.1", "1.1 is out of date, install the new version"), ("1.2", "1.2 is damaged, install it again")]
    {
        let mut ios = bare_entry(DevicePlatform::Ios, TrailPlatformSetupStatus::Ready, None);
        ios.components.push(TrailPlatformComponent {
            id: "app-instance".to_owned(),
            installed: false,
            version: Some(version.to_owned()),
            path: None,
            distribution: Some(TrailComponentDistribution {
                version: "1.2".to_owned(),
                download_bytes: 10_000_000,
                source: "https://example.com/package".to_owned(),
                license_id: "terms".to_owned(),
                managed: true,
            }),
        });
        let lines = status_lines(snapshot(vec![ios])).await;
        assert!(lines[1].starts_with(&format!("iOS app-instance  {expected} · managed by Trail · 1.2 (")), "{lines:?}");
    }
}

#[tokio::test]
async fn an_engine_job_shows_on_its_own_line_and_leaves_the_platform_alone() {
    for (phase, outcome, expected) in [
        (TrailPlatformSetupPhase::Preparing, None, "Preparing…"),
        (
            TrailPlatformSetupPhase::Downloading,
            Some(TrailPlatformSetupOutcome::Failed { class: TrailPlatformSetupFailureClass::Server }),
            "The download server returned an error.",
        ),
    ] {
        let mut ios = bare_entry(DevicePlatform::Ios, TrailPlatformSetupStatus::Ready, None);
        ios.components.push(TrailPlatformComponent {
            id: "app-instance".to_owned(),
            installed: false,
            version: None,
            path: None,
            distribution: None,
        });
        ios.component_jobs.push(TrailPlatformSetupJob {
            steps: vec![TrailPlatformSetupStepKind::Download],
            outcome,
            consecutive_failures: 2,
            component: Some("app-instance".to_owned()),
            ..job(phase)
        });
        assert_eq!(
            status_lines(snapshot(vec![ios])).await,
            [
                "iOS     Ready.".to_owned(),
                format!("iOS app-instance  not installed · {expected}"),
                FREE_DISK.to_owned()
            ]
        );
    }
}

/// iOS on Windows: an iPhone on a cable, whose pieces are Apple's service and driver.
fn real_iphone(
    service: bool,
    driver: Option<bool>,
    reason: Option<TrailPlatformSetupReason>,
) -> TrailPlatformSetupEntry {
    let status = if reason.is_none() { TrailPlatformSetupStatus::Ready } else { TrailPlatformSetupStatus::NeedsAction };
    let component = |id: &str, installed| TrailPlatformComponent {
        id: id.to_owned(),
        installed,
        version: None,
        path: None,
        distribution: None,
    };
    let mut entry = bare_entry(DevicePlatform::Ios, status, reason);
    entry.components.push(component("apple-usb-service", service));
    entry.components.extend(driver.map(|installed| component("apple-usb-driver", installed)));
    entry
}

#[tokio::test]
async fn an_iphone_on_windows_reads_what_is_left_for_the_person() {
    use TrailPlatformSetupReason::{AppleUsbServiceMissing, AppleUsbServiceStopped};
    for (entry, text) in [
        (real_iphone(false, None, Some(AppleUsbServiceMissing)), "Needs Apple's USB service to reach an iPhone."),
        (
            real_iphone(true, None, Some(AppleUsbServiceStopped)),
            "Apple's USB service is stopped. Trail needs it to reach an iPhone.",
        ),
        (real_iphone(true, None, None), "Apple's USB service is ready. Plug in the iPhone, unlock it and tap Trust."),
        (real_iphone(true, Some(true), None), "Apple's USB service is ready."),
        (
            real_iphone(true, Some(false), None),
            "Apple's USB service is ready, but Windows is not using Apple's driver for the iPhone yet. Let Windows Update finish, then unplug the iPhone and plug it in again.",
        ),
    ] {
        assert_eq!(state_line(entry).await, text);
    }
}

#[tokio::test]
async fn an_iphone_on_windows_that_fails_twice_is_not_sent_to_xcode() {
    let mut entry = real_iphone(false, None, Some(TrailPlatformSetupReason::AppleUsbServiceMissing));
    entry.job = Some(failed(TrailPlatformSetupFailureClass::Integrity, 2));
    assert_eq!(state_line(entry).await, "The download didn't match its checksum or signature.");
}

#[tokio::test]
async fn sizes_read_in_decimal_units() {
    for (bytes, text) in
        [(8_300_000_000, "8.3 GB"), (9_000_000_000, "9 GB"), (12_400_000_000, "12 GB"), (512_000_000, "512 MB")]
    {
        let mut sized = snapshot(Vec::new());
        sized.disk.free_bytes = bytes;
        assert_eq!(status_lines(sized).await, [format!("Free disk space: {text} on Macintosh HD")]);
    }
}

#[tokio::test]
async fn setup_with_no_subcommand_prints_the_state_and_json_prints_the_snapshot() {
    let backend = SetupBackend::new(missing());
    assert_eq!(run(&backend, &["setup"]).await, 0);
    assert!(backend.harness.output().contains("iOS"));
    assert!(backend.harness.output().contains("Free disk space"));

    let json = SetupBackend::new(missing());
    assert_eq!(run(&json, &["setup", "--json"]).await, 0);
    assert_eq!(json.harness.json()["command"], "setup.status");
    assert!(json.harness.output().contains("runtime_missing"));
}

#[tokio::test]
async fn start_without_confirm_prints_the_plan_exits_non_zero_and_starts_nothing() {
    let backend = SetupBackend::new(missing());
    assert_eq!(run(&backend, &["setup", "start", "ios"]).await, 1);

    assert_eq!(backend.starts(), Vec::<String>::new());
    let errors = backend.harness.errors();
    assert!(errors.contains("confirmation"), "{errors}");
    assert!(errors.contains("8.3 GB"), "{errors}");
    assert!(errors.contains("--confirm"), "{errors}");
}

#[tokio::test]
async fn start_confirm_detach_starts_one_job_with_the_build_and_model_and_returns() {
    let backend = SetupBackend::new(missing());
    let arguments = [
        "setup",
        "start",
        "ios",
        "--confirm",
        "--detach",
        "--build",
        "24A100",
        "--model",
        "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
        "--accept-license",
        "a",
        "--accept-license",
        "b",
        "--system-version",
        "36",
    ];
    assert_eq!(run(&backend, &arguments).await, 0);

    assert_eq!(backend.starts(), ["ios 24A100 com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro a,b 36 "]);
    assert!(backend.harness.output().contains("trail setup cancel ios"));
}

#[tokio::test]
async fn start_component_passes_the_repeatable_option_as_the_component_list() {
    let backend = SetupBackend::new(missing());
    let arguments = ["setup", "start", "android", "--confirm", "--detach", "--component", "platform-tools"];
    assert_eq!(run(&backend, &arguments).await, 0);

    assert_eq!(backend.starts(), ["android - -  - platform-tools"]);
}

#[tokio::test]
async fn app_instance_install_passes_only_the_named_component_and_its_license() {
    let backend = SetupBackend::new(missing());
    let arguments = [
        "setup",
        "start",
        "android",
        "--confirm",
        "--detach",
        "--component",
        "app-instance",
        "--accept-license",
        "terms",
    ];
    assert_eq!(run(&backend, &arguments).await, 0);
    assert_eq!(backend.starts(), ["android - - terms - app-instance"]);
}

fn removal_events(job: Value) -> SetupBackend {
    let response = serde_json::from_value(json!({
        "platforms": [{"platform":"android", "status":"needs_action", "plan":[], "componentJobs":[job]}],
        "disk": {"freeBytes": 120_000_000_000_i64, "volume":"Macintosh HD"},
        "metadata": {"protocolVersion": TrailProtocolVersion::CURRENT, "correlationId":"component-removal"}
    }))
    .unwrap();
    SetupBackend::observing(vec![response])
}

#[tokio::test]
async fn removing_a_component_follows_its_own_job_and_preserves_confirmation() {
    let mut finished = wire_job("installing");
    finished["platform"] = json!("android");
    finished["steps"] = json!(["remove"]);
    finished["outcome"] = json!("succeeded");
    let backend = removal_events(finished);
    let args = ["setup", "remove", "android", "--component", "app-instance", "--confirm"];
    assert_eq!(run(&backend, &args).await, 0, "{}", backend.harness.errors());
    assert_eq!(*locked(&backend.removals), [(DevicePlatform::Android, "app-instance".to_owned(), true)]);
    assert_eq!(backend.harness.output().trim(), "Removed Android app-instance.");
    assert!(backend.starts().is_empty());
}

#[tokio::test]
async fn removing_a_component_in_use_says_to_discard_the_open_app_instances() {
    let mut refused = wire_job("installing");
    refused["platform"] = json!("android");
    refused["steps"] = json!(["remove"]);
    refused["component"] = json!("app-instance");
    refused["outcome"] = json!("failed");
    refused["failureClass"] = json!("in_use");
    let backend = removal_events(refused);
    let args = ["setup", "remove", "android", "--component", "app-instance", "--confirm"];
    assert_eq!(run(&backend, &args).await, 1);
    let errors = backend.harness.errors();
    assert!(
        errors.contains(
            "[claim_conflict]: App instances are open. Discard them with `trail instance discard`, then try again."
        ),
        "{errors}"
    );
}

#[tokio::test]
async fn setup_remove_forwards_no_confirmation_by_default() {
    let backend = SetupBackend::new(missing());
    assert_ne!(run(&backend, &["setup", "remove", "android", "--component", "app-instance"]).await, 0);
    assert_eq!(*locked(&backend.removals), [(DevicePlatform::Android, "app-instance".to_owned(), false)]);
}

#[tokio::test]
async fn cancel_asks_the_daemon_to_cancel_the_platform() {
    let backend = SetupBackend::new(missing());
    assert_eq!(run(&backend, &["setup", "cancel", "ios"]).await, 0);

    assert!(backend.harness.output().contains("Cancelling the iOS setup."));
    assert_eq!(run(&backend, &["setup", "cancel", "ios", "--component", "app-instance"]).await, 0);
    assert!(backend.harness.output().contains("Cancelling the iOS app-instance setup."));

    let ios = api::DevicePlatform::Ios;
    assert_eq!(*locked(&backend.cancels), [(ios, None), (ios, Some("app-instance".to_owned()))]);
}

#[tokio::test]
async fn a_pending_license_stops_start_until_it_is_accepted_by_id() {
    let mut android = entry(TrailPlatformSetupStatus::NeedsAction, Some(TrailPlatformSetupReason::ToolsMissing));
    android.platform = DevicePlatform::Android;
    android.plan = download_plan();
    android.licenses = vec![TrailPlatformSetupLicense { id: "android-sdk-license".to_owned(), accepted: false }];
    let backend = SetupBackend::new(snapshot(vec![android]));

    assert_eq!(run(&backend, &["setup", "start", "android", "--confirm", "--detach"]).await, 1);
    assert_eq!(backend.starts(), Vec::<String>::new());
    assert!(backend.harness.errors().contains("--accept-license"));

    let accepted = ["setup", "start", "android", "--confirm", "--detach", "--accept-license", "android-sdk-license"];
    assert_eq!(run(&backend, &accepted).await, 0);
    assert_eq!(backend.starts().len(), 1);

    assert_eq!(run(&backend, &["setup", "license", "android", "x"]).await, 0);
    assert!(backend.harness.output().contains("License x text"));
}

#[tokio::test]
async fn an_unknown_platform_is_refused_by_the_parser() {
    let backend = SetupBackend::new(missing());
    assert_eq!(run(&backend, &["setup", "start", "windows", "--confirm"]).await, 64);
    assert_eq!(backend.starts(), Vec::<String>::new());
}

// Following a started job.

/// The `platformSetup` topic's value for one iOS entry.
fn wire(status: &str, reason: Option<&str>, job: Option<Value>) -> api::PlatformSetupResponse {
    let mut entry = json!({
        "platform": "ios",
        "status": status,
        "toolchain": {"name": "Xcode", "version": "27.2"},
        "system": {"name": "iOS", "version": "27.2", "installed": false},
        "device": {"name": "iPhone 18 Pro", "exists": false},
        "plan": [],
    });
    if let Some(reason) = reason {
        entry["reason"] = json!(reason);
    }
    if let Some(job) = job {
        entry["job"] = job;
    }
    serde_json::from_value(json!({
        "platforms": [entry],
        "disk": {"freeBytes": 120_000_000_000_i64, "volume": "Macintosh HD"},
        "metadata": {"protocolVersion": TrailProtocolVersion::CURRENT, "correlationId": "correlation-setup"},
    }))
    .unwrap()
}

fn wire_job(phase: &str) -> Value {
    json!({
        "id": "job-1",
        "platform": "ios",
        "steps": ["download", "install", "create_device"],
        "phase": phase,
        "consecutiveFailures": 0,
        "startedAtMilliseconds": 0,
        "updatedAtMilliseconds": 1000,
    })
}

fn running(job: Option<Value>) -> api::PlatformSetupResponse {
    wire("needs_action", Some("runtime_missing"), job)
}

const FOLLOW: [&str; 5] = ["setup", "start", "ios", "--confirm", "--json"];

/// Runs a followed start and returns its exit code with the stages the command reported.
async fn follow(backend: &SetupBackend) -> (i32, Vec<String>) {
    let stages = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::clone(&stages);
    let reporter = TrailProgressReporter::new(Duration::from_secs(3600), move |update| {
        locked(&seen).push(update.stage);
        std::future::ready(())
    });
    let code = TrailProgress::reporting(reporter, "test", run(backend, &FOLLOW)).await;
    let mut stages = locked(&stages).clone();
    // The reporter repeats the current stage; the test's own stage is not the command's.
    stages.dedup();
    stages.retain(|stage| stage != "test");
    (code, stages)
}

#[tokio::test]
async fn progress_comes_from_the_observation_until_the_job_succeeds() {
    let mut rated = wire_job("downloading");
    rated["bytesDone"] = json!(1_000_000_000_i64);
    rated["bytesTotal"] = json!(8_300_000_000_i64);
    rated["bytesPerSecond"] = json!(10_000_000);
    let mut succeeded = wire_job("creating");
    succeeded["outcome"] = json!("succeeded");
    let backend = SetupBackend::observing(vec![
        running(Some(wire_job("preparing"))),
        running(Some(rated)),
        running(Some(wire_job("installing"))),
        running(Some(succeeded)),
    ]);

    let (code, stages) = follow(&backend).await;

    assert_eq!(code, 0, "{}", backend.harness.errors());
    assert_eq!(stages, ["Contacting Apple…", "1 of 8.3 GB · 12 min", "Installing…"]);
    assert_eq!(backend.harness.json()["data"]["job"]["outcome"], json!({"succeeded": {}}));
}

#[tokio::test]
async fn a_failed_job_ends_the_follow_with_the_failure() {
    let mut failed = wire_job("downloading");
    failed["outcome"] = json!("failed");
    failed["failureClass"] = json!("network");
    let backend = SetupBackend::observing(vec![running(Some(failed))]);

    assert_eq!(follow(&backend).await.0, 1);

    let error = &backend.harness.json()["error"];
    assert_eq!(error["message"], "The download stopped: the connection dropped.");
    assert_eq!(error["retryable"], true);
}

#[tokio::test]
async fn ctrl_c_detaches_while_the_job_goes_on() {
    let mut backend = SetupBackend::observing(vec![running(Some(wire_job("preparing")))]);
    backend.open = true;
    let interrupt = Arc::new(tokio::sync::Notify::new());
    interrupt.notify_one();
    backend.harness.interrupt = Some(interrupt);

    assert_eq!(run(&backend, &["setup", "start", "ios", "--confirm"]).await, 0);

    let output = backend.harness.output();
    assert!(output.starts_with("Stopped watching. The iOS setup keeps running in the daemon;"), "{output}");
}

#[tokio::test]
async fn a_snapshot_without_the_job_and_a_ready_platform_ends_the_follow_as_success() {
    let mut backend = SetupBackend::observing(vec![wire("ready", None, None)]);
    backend.snapshot = wire("ready", None, None).try_into().unwrap();

    assert_eq!(run(&backend, &["setup", "start", "ios", "--confirm"]).await, 0);
    assert_eq!(backend.harness.output(), "iOS is ready.\n");
}

#[tokio::test]
async fn a_first_snapshot_from_before_the_job_does_not_end_the_follow() {
    let mut before = wire_job("installing");
    before["id"] = json!("an-earlier-job");
    before["outcome"] = json!("succeeded");
    let mut failed = wire_job("installing");
    failed["outcome"] = json!("failed");
    failed["failureClass"] = json!("network");
    let mut backend = SetupBackend::observing(vec![running(Some(before)), running(Some(failed))]);
    backend.snapshot = running(Some(wire_job("preparing"))).try_into().unwrap();

    let (code, stages) = follow(&backend).await;

    assert_eq!((code, stages.as_slice()), (1, ["Contacting Apple…".to_owned()].as_slice()));
    assert_eq!(backend.harness.json()["error"]["message"], "The download stopped: the connection dropped.");
}

#[tokio::test]
async fn a_snapshot_without_the_job_ends_the_follow_as_lost() {
    let backend = SetupBackend::observing(vec![running(None)]);

    assert_eq!(follow(&backend).await.0, 1);

    assert_eq!(
        backend.harness.json()["error"]["message"],
        "The iOS setup job is no longer reported. Run `trail setup` to see where it stands."
    );
}

#[tokio::test]
async fn android_setup_does_not_assume_a_specific_download_server() {
    use TrailPlatformSetupFailureClass as Failure;
    let mut preparing = job(TrailPlatformSetupPhase::Preparing);
    preparing.platform = DevicePlatform::Android;
    assert_eq!(job_line(preparing).await, "Preparing…");
    for (class, message) in [
        (Failure::Server, "The download server returned an error."),
        (Failure::Timeout, "The download server didn't respond."),
    ] {
        let mut job = failed(class, 2);
        job.platform = DevicePlatform::Android;
        assert_eq!(job_line(job).await, message);
    }
}
