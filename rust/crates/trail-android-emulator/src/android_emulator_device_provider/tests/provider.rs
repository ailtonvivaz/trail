use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tempfile::TempDir;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
    SharedCommandRunner,
};
use trail_android::tooling::{
    HostEnvironment, HostPlatform, HostTool, HostToolOverrides, HostToolResolution, HostToolSource, ResolvedHostTool,
};
use trail_android::{
    AndroidDeviceChangeWaiter, AndroidDeviceListChanges, AndroidDeviceUser, AndroidLauncherSettleProbe,
    AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreRecord, AndroidTalkBackSettings,
};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, RuntimeClock, SharedClock, TrailErrorCode, event_stream,
};
use trail_device::{
    DeviceDiscovery, DeviceDiscoveryProvider, DeviceObservedState, DevicePlatform, HostPlatformConfiguration,
    HostPlatformSetupReason, HostReadinessStatus,
};
use trail_runtime::{
    DevicePosture, DeviceShellFrameProvider, PlatformDeviceFrame, ScreenDisplay, ScreenGeometry, ScreenPixelSize,
    ScreenRect, SessionReadiness,
};
use trail_session::SessionAdapter;

use crate::test_support::AutoAdvancingClock;
use crate::{
    AndroidDeviceFrameResolving, AndroidEmulatorAdapter, AndroidEmulatorAdapterHost, AndroidEmulatorAdapterParts,
    AndroidEmulatorBootMode, AndroidEmulatorConfiguration, AndroidEmulatorLaunching, AndroidEmulatorQuickbootSnapshot,
};

const BOOT_ID: &str = "12345678-1234-4234-8234-123456789abc";
const DEVICES_HEADER: &str = "List of devices attached\n";
const DEVICES_RUNNING: &str = "List of devices attached\nemulator-5554 device transport_id:1\n";

fn tools() -> HostToolResolution {
    let tool = |tool, path: &str| ResolvedHostTool {
        tool,
        executable_path: path.into(),
        source: HostToolSource::ExplicitOverride,
        search_attempts: Vec::new(),
    };
    HostToolResolution { adb: tool(HostTool::Adb, "adb"), emulator: tool(HostTool::Emulator, "emulator") }
}

fn pixel() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap()
}

fn output(text: &str) -> Result<CommandResult, CommandError> {
    Ok(CommandResult {
        termination: CommandTermination::Exited(0),
        standard_output: text.to_owned(),
        standard_error: String::new(),
    })
}

fn failure(code: i32, standard_error: &str) -> Result<CommandResult, CommandError> {
    Ok(CommandResult {
        termination: CommandTermination::Exited(code),
        standard_output: String::new(),
        standard_error: standard_error.to_owned(),
    })
}

fn unexpected(command: &AndroidCommand, what: &str) -> Result<CommandResult, CommandError> {
    Err(CommandError::new(CommandErrorKind::SubprocessFailed, command, Some(what.to_owned())))
}

fn words(command: &AndroidCommand) -> Vec<&str> {
    command.arguments.iter().map(String::as_str).collect()
}

fn snapshot_save() -> Vec<String> {
    ["-s", "emulator-5554", "emu", "avd", "snapshot", "save", AndroidEmulatorQuickbootSnapshot::NAME]
        .map(str::to_owned)
        .to_vec()
}

fn kill() -> Vec<String> {
    ["-s", "emulator-5554", "emu", "kill"].map(str::to_owned).to_vec()
}

/// A clock that always reads `value` and whose sleeps return at once.
struct FixedClock(u64);

#[async_trait]
impl RuntimeClock for FixedClock {
    fn now(&self) -> u64 {
        self.0
    }

    async fn sleep_until(&self, _deadline_nanoseconds: u64) {
        tokio::task::yield_now().await;
    }
}

/// An adapter over fakes, its data and AVD homes in a folder of its own.
struct Fixture {
    adapter: Arc<AndroidEmulatorAdapter>,
    root: TempDir,
}

fn configuration(root: &Path) -> AndroidEmulatorConfiguration {
    AndroidEmulatorConfiguration::new(root.join("data"), root.join("artifacts"), root.join("artifacts"))
}

fn fixture(
    runner: SharedCommandRunner,
    clock: SharedClock,
    configure: impl FnOnce(&mut AndroidEmulatorAdapterParts),
) -> Fixture {
    let root = TempDir::new().unwrap();
    let mut parts = AndroidEmulatorAdapterParts::new(configuration(root.path()), Some(tools()), runner, clock);
    parts.avd_directory = root.path().join("avd");
    parts.avd_is_installed = Some(Arc::new(|_, _| true));
    configure(&mut parts);
    Fixture { adapter: AndroidEmulatorAdapter::from_parts(parts), root }
}

fn quick_boot(configuration: &mut AndroidEmulatorConfiguration, timeout: u64) {
    configuration.boot_timeout_nanoseconds = timeout;
    configuration.boot_poll_interval_nanoseconds = 1;
}

/// An adapter built the way the daemon builds it, on a host with nothing but `overrides`.
fn host_adapter(overrides: HostToolOverrides) -> (Arc<AndroidEmulatorAdapter>, TempDir) {
    let root = TempDir::new().unwrap();
    let mut environment = HostEnvironment::new(Vec::<(String, String)>::new(), HostPlatform::Posix);
    // No package manager folder either: the host's own Homebrew adb must not count.
    environment.package_manager_directories.clear();
    let adapter = AndroidEmulatorAdapter::new(AndroidEmulatorAdapterHost {
        configuration: configuration(root.path()),
        overrides,
        environment,
        ..AndroidEmulatorAdapterHost::default()
    });
    (adapter, root)
}

/// Provider discovers and resolves the same canonical Android device.
#[tokio::test]
async fn discovers_and_resolves() {
    let fixture = fixture(ProviderCommandExecutor::new(), Arc::new(FixedClock(99)), |_| {});

    let devices = fixture.adapter.discover_devices().await.unwrap();
    assert_eq!(devices.len(), 1);
    let device = devices[0].clone();
    assert_eq!(device.device_id.as_str(), "android-emulator:Pixel_API_36");
    assert_eq!(device.boot_identity.as_deref(), Some(BOOT_ID));
    assert_eq!(device.session_readiness, SessionReadiness::Ready);
    assert_eq!(device.observed_monotonic_nanoseconds, 99);

    let resolved = fixture.adapter.resolve_device(&device.device_id).await.unwrap();
    assert_eq!(resolved, device);
}

/// Host readiness reports a usable Android provider without starting a Session.
#[tokio::test]
async fn host_readiness_is_ready() {
    let fixture = fixture(ProviderCommandExecutor::new(), Arc::new(FixedClock(99)), |_| {});

    let probe = fixture.adapter.probe_host_readiness().await.unwrap();

    assert_eq!(probe.adapter_id, "android-emulator");
    assert_eq!(probe.platform, DevicePlatform::Android);
    assert_eq!(probe.status, HostReadinessStatus::Ready);
    assert_eq!(probe.available_device_count, 1);
    assert_eq!(probe.diagnostic, None);
    assert_eq!(probe.toolchain.map(|toolchain| toolchain.selection), Some("explicit_override".to_owned()));
}

/// Host readiness derives Android SDK root and source in toolchain evidence.
#[tokio::test]
async fn host_readiness_reports_android_sdk_toolchain() {
    let fixture = fixture(ProviderCommandExecutor::new(), Arc::new(FixedClock(99)), |parts| {
        let tool = |tool, path: &str| ResolvedHostTool {
            tool,
            executable_path: path.into(),
            source: HostToolSource::AndroidHome,
            search_attempts: Vec::new(),
        };
        parts.tools = Some(HostToolResolution {
            adb: tool(HostTool::Adb, "/Users/dev/Library/Android/sdk/platform-tools/adb"),
            emulator: tool(HostTool::Emulator, "/Users/dev/Library/Android/sdk/emulator/emulator"),
        });
    });

    let toolchain = fixture.adapter.probe_host_readiness().await.unwrap().toolchain.unwrap();

    assert_eq!(toolchain.selection, "android_home");
    assert_eq!(toolchain.path, "/Users/dev/Library/Android/sdk");
    assert_eq!(toolchain.version, "detected");
}

/// Provider rejects another namespace before running discovery.
#[tokio::test]
async fn rejects_another_namespace() {
    let executor = ProviderCommandExecutor::new();
    let fixture = fixture(executor.clone(), Arc::new(FixedClock(1)), |_| {});

    let error = fixture
        .adapter
        .resolve_device(&DeviceId::new(DeviceNamespace::IosSimulator, "not-android").unwrap())
        .await
        .expect_err("Expected another namespace to be rejected");
    assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
    assert_eq!(executor.call_count(), 0);
}

/// Missing Android SDK is reported lazily without preventing adapter construction.
#[tokio::test]
async fn missing_sdk_is_lazy() {
    let (adapter, _root) = host_adapter(HostToolOverrides::default());

    let error = adapter.discover_devices().await.expect_err("Expected missing Android SDK tooling to be reported.");
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

/// A host without any Android SDK reports the optional platform as not configured.
#[tokio::test]
async fn host_readiness_reports_absent_sdk_as_not_configured() {
    let (adapter, _root) = host_adapter(HostToolOverrides::default());

    let probe = adapter.probe_host_readiness().await.unwrap();

    assert_eq!(probe.status, HostReadinessStatus::NotConfigured);
    assert_eq!(probe.available_device_count, 0);
    assert_eq!(probe.setup_reason, Some(HostPlatformSetupReason::AndroidSdkNotFound));
    assert_eq!(probe.diagnostic.map(|diagnostic| diagnostic.code), Some("host_platform_not_configured".to_owned()));
    assert_ne!(adapter.host_platform_configuration().await, HostPlatformConfiguration::Configured);
}

fn adapter_before_setup(root: &TempDir) -> Arc<AndroidEmulatorAdapter> {
    let sdk = root.path().join("sdk");
    let mut environment = HostEnvironment::new([("ANDROID_HOME", sdk.to_str().unwrap())], HostPlatform::current());
    environment.package_manager_directories.clear();
    let host =
        AndroidEmulatorAdapterHost { configuration: configuration(root.path()), environment, ..Default::default() };
    AndroidEmulatorAdapter::from_host(host, StartProviderCommandExecutor::new(true, 2, &[]), root.path().join("avd"))
}

fn install_tool(sdk: &Path, folder: &str, name: &str) {
    let directory = sdk.join(folder);
    std::fs::create_dir_all(&directory).unwrap();
    let path = directory.join(trail_host::process::executable_name(name));
    std::fs::write(&path, []).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
}

fn finish_setup(root: &TempDir) {
    let avd = root.path().join("avd/Pixel_API_36.avd");
    std::fs::create_dir_all(&avd).unwrap();
    std::fs::write(avd.join("config.ini"), "avd.ini.displayname=Pixel\n").unwrap();
    install_tool(&root.path().join("sdk"), "emulator", "emulator");
}

#[tokio::test]
async fn sdk_installed_after_startup_is_visible_to_doctor() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/155
    let root = TempDir::new().unwrap();
    let adapter = adapter_before_setup(&root);
    let sdk = root.path().join("sdk");
    assert_eq!(adapter.probe_host_readiness().await.unwrap().status, HostReadinessStatus::NotConfigured);

    install_tool(&sdk, "platform-tools", "adb");
    assert_eq!(adapter.probe_host_readiness().await.unwrap().status, HostReadinessStatus::Unavailable);

    finish_setup(&root);
    let probe = adapter.probe_host_readiness().await.unwrap();
    assert_eq!(probe.status, HostReadinessStatus::Ready);
    assert_eq!(probe.available_device_count, 1);
    assert_eq!(probe.toolchain.unwrap().path, sdk.to_string_lossy());
}

#[tokio::test]
async fn sdk_installed_after_startup_is_visible_to_discovery_before_doctor() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/155
    let root = TempDir::new().unwrap();
    let adapter = adapter_before_setup(&root);
    let discovery = DeviceDiscovery::new(vec![adapter.clone()]);
    assert!(discovery.discover().await.configuration_required);

    install_tool(&root.path().join("sdk"), "platform-tools", "adb");
    finish_setup(&root);
    let snapshot = discovery.discover().await;
    assert_eq!(snapshot.devices.len(), 1);
    assert_eq!(snapshot.devices[0].device_id, pixel());
    assert_eq!(snapshot.devices[0].observed_state, DeviceObservedState::Stopped);
    assert_eq!(adapter.probe_host_readiness().await.unwrap().status, HostReadinessStatus::Ready);
}

/// A broken explicit adb override stays an unavailable, typed host-tool failure.
#[tokio::test]
async fn host_readiness_preserves_broken_override_diagnostic() {
    let (adapter, _root) =
        host_adapter(HostToolOverrides { adb_path: Some("/missing/trail-test-adb".into()), emulator_path: None });

    let probe = adapter.probe_host_readiness().await.unwrap();

    assert_eq!(probe.status, HostReadinessStatus::Unavailable);
    assert_eq!(
        probe.diagnostic.map(|diagnostic| diagnostic.code),
        Some("android_host_tool_override_unavailable".to_owned())
    );
    assert_eq!(adapter.host_platform_configuration().await, HostPlatformConfiguration::Configured);
}

/// A stopped AVD is launched and returned after common discovery reports readiness.
#[tokio::test]
async fn starts_stopped_avd() {
    let executor = StartProviderCommandExecutor::new(true, 1, &[]);
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let fixture = fixture(executor, Arc::new(AutoAdvancingClock::default()), |parts| {
        quick_boot(&mut parts.configuration, 1_000_000_000);
        parts.emulator_launcher = Some(launcher.clone());
    });

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert!(!result.already_started);
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
    assert_eq!(launcher.calls(), vec!["emulator|Pixel_API_36"]);
}

/// A cold Windows guest can spend several minutes setting up Android after it appears.
#[tokio::test]
async fn cold_start_only_extends_the_wait_for_a_visible_booting_guest() {
    use AndroidEmulatorBootMode::{Cold, Snapshot};
    for (mode, absent, booting, succeeds) in
        [(Snapshot, 1, 4, false), (Cold, 5, 0, false), (Cold, 1, 8, false), (Cold, 1, 4, cfg!(windows))]
    {
        let guest = StartProviderCommandExecutor::new(true, absent, &[]);
        guest.state.lock().unwrap().booting_reads = booting;
        let launcher = RecordingEmulatorLauncher::new(mode, true);
        let fixture = fixture(guest, Arc::new(AutoAdvancingClock::default()), |parts| {
            parts.configuration.boot_poll_interval_nanoseconds = 100_000_000_000;
            parts.emulator_launcher = Some(launcher.clone());
        });
        let result = fixture.adapter.start_device(&pixel()).await;
        if succeeds {
            assert_eq!(result.unwrap().device.session_readiness, SessionReadiness::Ready);
        } else {
            assert_eq!(result.unwrap_err().code, TrailErrorCode::Timeout);
        }
        assert_eq!(launcher.calls(), vec!["emulator|Pixel_API_36"]);
    }
}

/// A start never saves the quickboot snapshot: only the stop does.
#[tokio::test]
async fn start_does_not_save_snapshot() {
    let provider = |executor: Arc<StartProviderCommandExecutor>, launcher: Arc<RecordingEmulatorLauncher>| {
        fixture(executor, Arc::new(AutoAdvancingClock::default()), |parts| {
            quick_boot(&mut parts.configuration, 1_000_000_000);
            parts.emulator_launcher = Some(launcher);
        })
    };

    for launcher in [
        RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Cold, true),
        RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true),
        RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, false),
    ] {
        let executor = StartProviderCommandExecutor::new(true, 1, &[]);
        provider(executor.clone(), launcher).adapter.start_device(&pixel()).await.unwrap();
        assert_eq!(executor.snapshot_saves(), 0);
    }

    let forced_launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    provider(StartProviderCommandExecutor::new(true, 1, &[]), forced_launcher.clone())
        .adapter
        .start_device_with_cold_boot(&pixel(), true)
        .await
        .unwrap();
    assert_eq!(forced_launcher.calls(), vec!["emulator|Pixel_API_36|cold"]);
}

/// An Emulator that answers nothing from the moment it saves its snapshot until `saved`.
struct SavingProviderCommandExecutor {
    guest: Arc<StopProviderCommandExecutor>,
    saving: tokio::sync::watch::Sender<bool>,
    saved: tokio::sync::Notify,
}

impl CommandRunner for SavingProviderCommandExecutor {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        if command.arguments == snapshot_save() {
            self.saving.send_replace(true);
            self.saved.notified().await;
            self.saving.send_replace(false);
        } else if command.arguments.first().is_some_and(|argument| argument == "-s") {
            self.saving.subscribe().wait_for(|saving| !saving).await.unwrap();
        }
        self.guest.run(command, timeout).await
    }
}

/// Listing the devices never waits for an Emulator that saves its state to turn off.
#[tokio::test(start_paused = true)]
async fn listing_does_not_wait_for_an_emulator_that_saves_its_state() {
    let executor = Arc::new(SavingProviderCommandExecutor {
        guest: StopProviderCommandExecutor::new(true, &[]),
        saving: tokio::sync::watch::Sender::new(false),
        saved: tokio::sync::Notify::new(),
    });
    let fixture = fixture(executor.clone(), Arc::new(AutoAdvancingClock::default()), |_| {});
    let mut saving = executor.saving.subscribe();
    let listing = async {
        saving.wait_for(|saving| *saving).await.unwrap();
        let listed = tokio::time::timeout(Duration::from_secs(60), fixture.adapter.discover_devices()).await;
        executor.saved.notify_one();
        listed
    };

    let device_id = pixel();
    let (stopped, listed) = tokio::join!(fixture.adapter.stop_device(&device_id), listing);

    let devices = listed.expect("the list waited for the Emulator").unwrap();
    let states: Vec<_> = devices.iter().map(|device| (device.device_id.clone(), device.observed_state)).collect();
    assert_eq!(states, [(device_id.clone(), DeviceObservedState::Transitioning)]);
    assert_eq!(stopped.unwrap().device.observed_state, DeviceObservedState::Stopped);
}

/// An Emulator that closes on its own ends the start at once, not at the boot deadline.
#[tokio::test]
async fn start_ends_when_the_emulator_closes_on_its_own() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let fixture = fixture(StartProviderCommandExecutor::new(true, usize::MAX, &[]), clock, |parts| {
        parts.emulator_launcher = Some(Arc::new(ClosingEmulatorLauncher));
    });

    // The clock never moves: a start that waited would hang.
    let device = pixel();
    let start = tokio::time::timeout(Duration::from_secs(10), fixture.adapter.start_device(&device));
    let error = start.await.expect("the start waited for a guest that will not come").unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.detail_value("reason"), Some("emulator_exited"));
}

/// Start waits for the launcher to be the resumed activity before returning.
#[tokio::test]
async fn start_waits_for_launcher() {
    let executor = StartProviderCommandExecutor::new(
        true,
        1,
        &["com.android.systemui", "com.android.systemui", "com.example.launcher"],
    );
    let fixture = fixture(executor.clone(), Arc::new(AutoAdvancingClock::default()), |parts| {
        quick_boot(&mut parts.configuration, 5_000_000_000);
        parts.emulator_launcher = Some(RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true));
    });

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
    assert_eq!(executor.resumed_reads(), 3);
}

/// The boot Trail starts ends with stylus handwriting off, and an Emulator that refuses the setting
/// still starts. One that was already running is left as it is.
#[tokio::test]
async fn start_turns_off_stylus_handwriting() {
    let stylus = |executor: &StopProviderCommandExecutor| {
        let writes = |arguments: &Vec<String>| arguments.last().is_some_and(|word| word.contains("stylus_handwriting"));
        executor.arguments().into_iter().filter(writes).collect::<Vec<_>>()
    };
    for already_running in [false, true] {
        // The guest fails every command it does not know, the setting among them.
        let guest = StopProviderCommandExecutor::new(true, &[]);
        guest.state.lock().unwrap().stopped = !already_running;
        let launcher = Arc::new(RelaunchingEmulatorLauncher {
            launcher: RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Cold, true),
            guest: guest.clone(),
        });
        let fixture = fixture(guest.clone(), Arc::new(AutoAdvancingClock::default()), |parts| {
            quick_boot(&mut parts.configuration, 1_000_000_000);
            parts.emulator_launcher = Some(launcher);
        });

        let result = fixture.adapter.start_device(&pixel()).await.unwrap();

        assert_eq!(result.already_started, already_running);
        let script = "if [ \"$(settings get secure stylus_handwriting_enabled)\" = null ]; \
                      then settings put secure stylus_handwriting_enabled 0; fi";
        let expected = vec!["-s".to_owned(), "emulator-5554".to_owned(), "shell".to_owned(), script.to_owned()];
        assert_eq!(stylus(&guest), if already_running { vec![] } else { vec![expected] });
    }
}

/// An already running AVD is idempotent and is never relaunched.
#[tokio::test]
async fn started_avd_is_idempotent() {
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let fixture = fixture(ProviderCommandExecutor::new(), Arc::new(FixedClock(99)), |parts| {
        parts.emulator_launcher = Some(launcher.clone());
    });

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert!(result.already_started);
    assert!(launcher.calls().is_empty());
}

/// A cold boot asked of a running AVD is refused instead of reported as started.
#[tokio::test]
async fn cold_boot_of_running_avd_is_refused() {
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let fixture = fixture(ProviderCommandExecutor::new(), Arc::new(FixedClock(99)), |parts| {
        parts.emulator_launcher = Some(launcher.clone());
    });

    assert!(fixture.adapter.start_device_with_cold_boot(&pixel(), true).await.is_err());
    assert!(launcher.calls().is_empty());
}

fn stop_fixture(executor: Arc<StopProviderCommandExecutor>) -> Fixture {
    fixture(executor, Arc::new(FixedClock(99)), |parts| {
        parts.configuration.stop_poll_interval_nanoseconds = 1;
    })
}

/// Stopping a ready guest saves the quickboot snapshot before killing it; a booting one does not.
#[tokio::test]
async fn stop_saves_snapshot_first() {
    async fn stopped(boot_complete: bool) -> Vec<Vec<String>> {
        let executor = StopProviderCommandExecutor::new(boot_complete, &[Kill::Works]);
        stop_fixture(executor.clone()).adapter.stop_device(&pixel()).await.unwrap();
        executor.arguments()
    }

    let ready = stopped(true).await;
    let saved_at = ready.iter().position(|arguments| *arguments == snapshot_save()).unwrap();
    assert!(saved_at < ready.iter().position(|arguments| *arguments == kill()).unwrap());

    let booting = stopped(false).await;
    assert!(!booting.contains(&snapshot_save()));
    assert!(booting.contains(&kill()));
}

/// The next boot restores what this stop saved, or nothing: never the state of an earlier run.
#[tokio::test]
async fn a_stop_that_saves_nothing_drops_the_older_snapshot() {
    async fn snapshot_stays(boot_complete: bool, save_answer: &'static str) -> bool {
        let fixture = stop_fixture(StopProviderCommandExecutor::answering(boot_complete, &[Kill::Works], save_answer));
        let snapshot =
            fixture.root.path().join("avd/Pixel_API_36.avd/snapshots").join(AndroidEmulatorQuickbootSnapshot::NAME);
        std::fs::create_dir_all(&snapshot).unwrap();
        std::fs::write(snapshot.join("snapshot.pb"), b"older").unwrap();
        fixture.adapter.stop_device(&pixel()).await.unwrap();
        snapshot.exists()
    }

    assert!(snapshot_stays(true, "OK\n").await);
    assert!(!snapshot_stays(true, "KO: Snapshot save is skipped. Reason: UNSUPPORTED_VK_APP\r\n").await);
    assert!(!snapshot_stays(false, "OK\n").await);
}

/// A hung Android is stopped, but its state is not what the next boot restores.
#[tokio::test]
async fn a_hung_guest_is_stopped_and_not_saved() {
    let executor = StopProviderCommandExecutor::hung(&[Kill::Works]);

    let result = stop_fixture(executor.clone()).adapter.stop_device(&pixel()).await.unwrap();

    assert_eq!(result.device.observed_state, DeviceObservedState::Stopped);
    assert!(!executor.arguments().contains(&snapshot_save()));
}

/// A snapshot that brings back a hung Android is dropped and the same start boots cold.
#[tokio::test]
async fn a_restored_hung_guest_boots_cold() {
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let executor = StopProviderCommandExecutor::hung(&[Kill::Works]);
    executor.state.lock().unwrap().stopped = true;
    let relaunched = RelaunchingEmulatorLauncher { launcher: launcher.clone(), guest: executor.clone() };
    let fixture = fixture(executor.clone(), Arc::new(AutoAdvancingClock::default()), |parts| {
        quick_boot(&mut parts.configuration, 5_000_000_000);
        parts.emulator_launcher = Some(Arc::new(relaunched));
    });
    let snapshot =
        fixture.root.path().join("avd/Pixel_API_36.avd/snapshots").join(AndroidEmulatorQuickbootSnapshot::NAME);
    std::fs::create_dir_all(&snapshot).unwrap();

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
    assert_eq!(launcher.calls(), vec!["emulator|Pixel_API_36", "emulator|Pixel_API_36|cold"]);
    assert!(executor.arguments().contains(&kill()));
    assert!(!snapshot.exists());
}

/// Device stop resolves a transitioning AVD serial, kills it, and confirms shutdown.
#[tokio::test]
async fn device_stop_kills_transitioning_avd() {
    let executor = StopProviderCommandExecutor::new(false, &[Kill::Works]);
    let fixture = stop_fixture(executor.clone());

    let result = fixture.adapter.stop_device(&pixel()).await.unwrap();

    assert!(!result.already_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Stopped);
    assert!(executor.arguments().contains(&kill()));
}

/// A guest that finished booting reads as started, not as changing: a kill that keeps failing is
/// then reported.
async fn stop_with(kills: &[Kill]) -> (trail_base::TrailResult<trail_device::DeviceStopResult>, usize) {
    let executor = StopProviderCommandExecutor::new(true, kills);
    let result = stop_fixture(executor.clone()).adapter.stop_device(&pixel()).await;
    let count = executor.arguments().iter().filter(|arguments| **arguments == kill()).count();
    (result, count)
}

/// A shutdown command refused while the emulator goes off counts as stopped.
#[tokio::test]
async fn refused_kill_of_an_emulator_going_down_is_stopped() {
    let (result, kills) = stop_with(&[Kill::FailsWhileGoingDown]).await;
    assert_eq!(result.unwrap().device.observed_state, DeviceObservedState::Stopped);
    assert_eq!(kills, 1);
}

/// A shutdown command that fails once is retried once.
#[tokio::test]
async fn failed_kill_is_retried_once() {
    let (result, kills) = stop_with(&[Kill::FailsAndStays, Kill::Works]).await;
    assert_eq!(result.unwrap().device.observed_state, DeviceObservedState::Stopped);
    assert_eq!(kills, 2);
}

/// A shutdown command that keeps failing reports adb's exit status.
#[tokio::test]
async fn twice_failed_kill_reports_status() {
    let (result, _) = stop_with(&[Kill::FailsAndStays, Kill::FailsAndStays]).await;
    let error = result.expect_err("Two failed shutdown commands must fail the stop");
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.detail_value("adbStatus"), Some("exited 1"));
}

/// An Emulator that refuses to turn off is ended by force, and the older snapshot goes with it.
#[tokio::test]
async fn an_emulator_that_refuses_to_stop_is_ended_by_force() {
    let executor = StopProviderCommandExecutor::new(true, &[Kill::FailsAndStays, Kill::FailsAndStays]);
    let ending = executor.clone();
    let fixture = fixture(executor, Arc::new(FixedClock(99)), |parts| {
        parts.configuration.stop_poll_interval_nanoseconds = 1;
        parts.emulator_launcher = Some(Arc::new(EndingEmulatorLauncher(ending)));
    });
    let snapshot =
        fixture.root.path().join("avd/Pixel_API_36.avd/snapshots").join(AndroidEmulatorQuickbootSnapshot::NAME);
    std::fs::create_dir_all(&snapshot).unwrap();

    let result = fixture.adapter.stop_device(&pixel()).await.unwrap();

    assert!(!result.already_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Stopped);
    assert!(!snapshot.exists());
}

/// adb no longer lists the Emulator, but its process hangs on.
#[tokio::test]
async fn a_process_adb_lost_is_ended_and_not_called_already_stopped() {
    let executor = StopProviderCommandExecutor::new(true, &[]);
    executor.state.lock().unwrap().stopped = true;
    let ending = executor.clone();
    let hung = fixture(executor.clone(), Arc::new(FixedClock(99)), |parts| {
        parts.emulator_launcher = Some(Arc::new(EndingEmulatorLauncher(ending)));
    });
    assert!(!hung.adapter.stop_device(&pixel()).await.unwrap().already_stopped);

    let gone = stop_fixture(executor);
    assert!(gone.adapter.stop_device(&pixel()).await.unwrap().already_stopped);
}

/// Restart reboots the guest in place and waits for a new completed boot.
#[tokio::test]
async fn restart_reboots_guest_and_waits_for_new_boot() {
    let executor = RebootProviderCommandExecutor::new();
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let fixture = fixture(executor.clone(), Arc::new(FixedClock(99)), |parts| {
        quick_boot(&mut parts.configuration, 1_000_000_000);
        parts.emulator_launcher = Some(launcher.clone());
    });

    let result = fixture.adapter.restart_device(&pixel()).await.unwrap();

    assert!(!result.was_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
    assert_eq!(result.device.boot_identity.as_deref(), Some(RebootProviderCommandExecutor::NEW_BOOT));
    let arguments = executor.arguments();
    let reboot = ["-s", "emulator-5554", "reboot"].map(str::to_owned).to_vec();
    assert_eq!(arguments.iter().filter(|arguments| **arguments == reboot).count(), 1);
    // In place: the emulator is never killed nor relaunched, and the screen is never unlocked.
    assert!(!arguments.contains(&kill()));
    assert!(launcher.calls().is_empty());
    assert!(!arguments.iter().any(|arguments| arguments.iter().any(|word| word == "input" || word == "wm")));
    // The old boot, still reported once right after `reboot`, did not end the wait.
    assert!(executor.post_reboot_device_lists() >= 4);
}

/// Shutdown puts back TalkBack this process turned on when no ready Session did; another daemon's
/// record waits.
#[tokio::test]
async fn shutdown_restores_talkback_left_on() {
    for own_record in [true, false] {
        let executor = TalkBackRestoreCommandExecutor::new();
        let fixture = fixture(executor.clone(), Arc::new(FixedClock(99)), |_| {});
        let files = AndroidTalkBackRestoreFiles::new(&fixture.root.path().join("data"));
        let before = AndroidTalkBackSettings {
            enabled_accessibility_services: None,
            accessibility_enabled: Some("0".to_owned()),
            default_speech_engine: Some("com.google.android.tts".to_owned()),
            speech_volume: None,
        };
        let mut record = AndroidTalkBackRestoreRecord::new(before.clone());
        if !own_record {
            record.owner = "a-dead-daemon".to_owned();
        }
        files.save(&record, &pixel()).unwrap();

        assert!(fixture.adapter.shutdown_adapter().await.is_empty());

        let writes: Vec<Vec<String>> = executor
            .arguments()
            .into_iter()
            .filter(|arguments| arguments.len() == 4 && arguments[2] == "shell" && arguments[3].contains("settings"))
            .collect();
        if own_record {
            assert_eq!(
                writes,
                vec![vec!["-s".to_owned(), "emulator-5554".to_owned(), "shell".to_owned(), before.write_script()]]
            );
            assert!(files.load(&pixel()).unwrap().is_none());
        } else {
            // Not this process's change: the next acquisition puts it back.
            assert!(writes.is_empty());
            assert!(files.load(&pixel()).unwrap().is_some());
        }
    }
}

/// Restarting a stopped AVD only starts it.
#[tokio::test]
async fn restart_starts_stopped_avd() {
    // Restart resolves once, then start resolves again before launching.
    let executor = StartProviderCommandExecutor::new(true, 2, &[]);
    let launcher = RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true);
    let fixture = fixture(executor, Arc::new(AutoAdvancingClock::default()), |parts| {
        quick_boot(&mut parts.configuration, 1_000_000_000);
        parts.emulator_launcher = Some(launcher.clone());
    });

    let result = fixture.adapter.restart_device(&pixel()).await.unwrap();

    assert!(result.was_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    assert_eq!(launcher.calls(), vec!["emulator|Pixel_API_36"]);
}

/// Start waits for adb's device-list signal while the AVD is absent, not on the poll interval.
#[tokio::test]
async fn start_follows_device_list_signals() {
    // Resolve plus two reads see no instance; the poll interval and the safety net never come on
    // a clock that does not move, so only the signals can end the waits.
    let executor = StartProviderCommandExecutor::new(true, 3, &[]);
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let (sender, changes) = event_stream::<()>(Buffering::Unbounded);
    let changes = Mutex::new(Some(changes));
    let device_changes: AndroidDeviceListChanges =
        Arc::new(move || changes.lock().unwrap().take().expect("one change stream per start"));
    let fixture = fixture(executor, clock.clone(), |parts| {
        parts.configuration.boot_timeout_nanoseconds = 20_000_000_000;
        parts.configuration.boot_poll_interval_nanoseconds = 120_000_000_000;
        parts.configuration.device_change_safety_interval_nanoseconds = 120_000_000_000;
        parts.emulator_launcher = Some(RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true));
        parts.device_changes = Some(device_changes);
    });
    let signals = tokio::spawn(signal_each_wait(clock, sender, 20));

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
    signals.abort();
}

/// A scripted change stream: up to `count` signals, each once the start parks waiting for one. The
/// start may park its next wait before this task runs again, so a parked sleep is answered as it
/// is found; a signal sent while the previous wait is still ending is coalesced by the waiter.
async fn signal_each_wait(clock: Arc<FakeRuntimeClock>, sender: EventSender<()>, count: usize) {
    for _ in 0..count {
        clock.wait_for_pending_sleeps(1).await;
        sender.send(());
        // Lets the waiter's pump and the start run before the next look.
        tokio::task::yield_now().await;
    }
}

/// Start falls back to the safety interval when the tracker never signals.
#[tokio::test]
async fn start_falls_back_to_safety_interval() {
    let executor = StartProviderCommandExecutor::new(true, 3, &[]);
    let senders: Arc<Mutex<Vec<EventSender<()>>>> = Arc::default();
    let device_changes: AndroidDeviceListChanges = Arc::new({
        let senders = senders.clone();
        move || {
            let (sender, stream) = event_stream(Buffering::Unbounded);
            senders.lock().unwrap().push(sender);
            stream
        }
    });
    let fixture = fixture(executor, Arc::new(AutoAdvancingClock::default()), |parts| {
        parts.configuration.boot_timeout_nanoseconds = 20_000_000_000;
        parts.configuration.boot_poll_interval_nanoseconds = 120_000_000_000;
        parts.configuration.device_change_safety_interval_nanoseconds = 5_000_000;
        parts.emulator_launcher = Some(RecordingEmulatorLauncher::new(AndroidEmulatorBootMode::Snapshot, true));
        parts.device_changes = Some(device_changes);
    });

    let result = fixture.adapter.start_device(&pixel()).await.unwrap();

    assert_eq!(result.device.session_readiness, SessionReadiness::Ready);
}

/// The change latch coalesces a signal that arrives before the wait and times out otherwise.
#[tokio::test]
async fn change_latch_coalesces_and_times_out() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let (sender, changes) = event_stream::<()>(Buffering::Unbounded);
    let waiter = Arc::new(AndroidDeviceChangeWaiter::new(changes, clock.clone()));
    sender.send(());
    sender.send(());
    tokio::task::yield_now().await;
    // Returns at once: a signal is pending.
    waiter.wait(Duration::from_secs(120)).await;
    // The second signal was coalesced: this wait runs to its timeout.
    let second = tokio::spawn({
        let waiter = waiter.clone();
        async move { waiter.wait(Duration::from_millis(20)).await }
    });
    clock.wait_for_pending_sleeps(1).await;
    assert!(!second.is_finished());
    clock.advance_by(19_999_999);
    tokio::task::yield_now().await;
    assert!(!second.is_finished());
    clock.advance_by(1);
    second.await.unwrap();
}

/// A Session-less fold gets its boot-posture shell only while stopped or booting, never running.
#[tokio::test]
async fn fold_shell_only_when_not_running() {
    let resolver = Arc::new(CountingFoldResolver::default());
    let fixture = fixture(Arc::new(TwoFoldsCommandExecutor), Arc::new(FixedClock(99)), |parts| {
        parts.device_frame_resolver = Some(resolver.clone());
    });
    fixture.adapter.resolve_shell_frame(&DeviceId::parse("android-emulator:Fold_Running").unwrap()).await.unwrap();
    assert!(resolver.resolved().is_empty());
    fixture.adapter.resolve_shell_frame(&DeviceId::parse("android-emulator:Fold_Stopped").unwrap()).await.unwrap();
    assert_eq!(resolver.resolved(), vec!["Fold_Stopped"]);
}

/// Two fold AVDs, one running (`emulator-5554`), one stopped.
struct TwoFoldsCommandExecutor;

impl CommandRunner for TwoFoldsCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        match words(&command).as_slice() {
            ["-list-avds"] => output("Fold_Running\nFold_Stopped\n"),
            ["devices", "-l"] => output(DEVICES_RUNNING),
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Fold_Running\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"] => output("1\n"),
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"] => {
                output(&format!("{BOOT_ID}\n"))
            }
            _ => unexpected(&command, "Unexpected provider test command."),
        }
    }
}

/// A foldable's natural geometry for every AVD; records which ones get a shell resolved.
#[derive(Default)]
struct CountingFoldResolver {
    resolved: Mutex<Vec<String>>,
}

impl CountingFoldResolver {
    fn resolved(&self) -> Vec<String> {
        self.resolved.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidDeviceFrameResolving for CountingFoldResolver {
    async fn resolve_device_frame(
        &self,
        avd_name: &str,
        _screen_geometry: &ScreenGeometry,
    ) -> Option<PlatformDeviceFrame> {
        self.resolved.lock().unwrap().push(avd_name.to_owned());
        None
    }

    async fn natural_screen_geometry(&self, _avd_name: &str) -> Option<ScreenGeometry> {
        let pixels = ScreenPixelSize::new(2_208, 1_840).ok()?;
        let viewport = ScreenRect::new(0.0, 0.0, 841.0, 701.0).ok()?;
        ScreenGeometry::new(
            viewport,
            Some(pixels),
            2.625,
            None,
            Some(ScreenDisplay::new(0, 2, Some(DevicePosture::Unfolded), pixels, 0).ok()?),
            None,
        )
        .ok()
    }
}

struct ProviderCommandExecutor {
    call_count: Mutex<usize>,
}

impl ProviderCommandExecutor {
    fn new() -> Arc<Self> {
        Arc::new(Self { call_count: Mutex::default() })
    }

    fn call_count(&self) -> usize {
        *self.call_count.lock().unwrap()
    }
}

impl CommandRunner for ProviderCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        *self.call_count.lock().unwrap() += 1;
        match words(&command).as_slice() {
            ["-list-avds"] => output("Pixel_API_36\n"),
            ["devices", "-l"] => output(DEVICES_RUNNING),
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Pixel_API_36\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"] => output("1\n"),
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"] => {
                output(&format!("{BOOT_ID}\n"))
            }
            _ => unexpected(&command, "Unexpected provider test command."),
        }
    }
}

struct StartState {
    device_list_count: usize,
    booting_reads: usize,
    /// Resumed-activity reads still to answer, in order; the last one repeats. Empty: the guest
    /// answers nothing the settle probe can read.
    resumed_packages: Vec<String>,
    resumed_reads: usize,
    snapshot_saves: usize,
}

struct StartProviderCommandExecutor {
    initially_stopped: bool,
    /// How many `adb devices` reads still see no running instance (one per resolve).
    stopped_device_lists: usize,
    state: Mutex<StartState>,
}

impl StartProviderCommandExecutor {
    fn new(initially_stopped: bool, stopped_device_lists: usize, resumed_packages: &[&str]) -> Arc<Self> {
        Arc::new(Self {
            initially_stopped,
            stopped_device_lists,
            state: Mutex::new(StartState {
                device_list_count: 0,
                booting_reads: 0,
                resumed_packages: resumed_packages.iter().map(|package| (*package).to_owned()).collect(),
                resumed_reads: 0,
                snapshot_saves: 0,
            }),
        })
    }

    fn resumed_reads(&self) -> usize {
        self.state.lock().unwrap().resumed_reads
    }

    fn snapshot_saves(&self) -> usize {
        self.state.lock().unwrap().snapshot_saves
    }
}

impl CommandRunner for StartProviderCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut state = self.state.lock().unwrap();
        let arguments = command.arguments.clone();
        let serial_prefixed = |tail: Vec<String>| {
            let mut all = vec!["-s".to_owned(), "emulator-5554".to_owned()];
            all.extend(tail);
            all
        };
        if arguments == serial_prefixed(AndroidLauncherSettleProbe::home_arguments(AndroidDeviceUser::OWNER))
            && !state.resumed_packages.is_empty()
        {
            return output("priority=0\ncom.example.launcher/.Home\n");
        }
        if arguments == serial_prefixed(AndroidLauncherSettleProbe::resumed_arguments())
            && !state.resumed_packages.is_empty()
        {
            state.resumed_reads += 1;
            let package = if state.resumed_packages.len() > 1 {
                state.resumed_packages.remove(0)
            } else {
                state.resumed_packages[0].clone()
            };
            return output(&format!("  topResumedActivity=ActivityRecord{{ab u0 {package}/.Main t1}}\n"));
        }
        if arguments == snapshot_save() {
            state.snapshot_saves += 1;
            return output("OK\n");
        }
        match words(&command).as_slice() {
            ["-list-avds"] => output("Pixel_API_36\n"),
            ["devices", "-l"] => {
                state.device_list_count += 1;
                if self.initially_stopped && state.device_list_count <= self.stopped_device_lists {
                    output(DEVICES_HEADER)
                } else {
                    output(DEVICES_RUNNING)
                }
            }
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Pixel_API_36\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"] if state.booting_reads > 0 => {
                state.booting_reads -= 1;
                output("0\n")
            }
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"] => output("1\n"),
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"] => {
                output(&format!("{BOOT_ID}\n"))
            }
            ["-s", "emulator-5554", "shell", "am", "get-current-user"] => output("0\n"),
            _ => unexpected(&command, "Unexpected Android start command."),
        }
    }
}

struct RecordingEmulatorLauncher {
    observed_calls: Mutex<Vec<String>>,
    boot_mode: AndroidEmulatorBootMode,
    restored: bool,
}

impl RecordingEmulatorLauncher {
    /// A snapshot boot that restored issues no snapshot save on start.
    fn new(boot_mode: AndroidEmulatorBootMode, restored: bool) -> Arc<Self> {
        Arc::new(Self { observed_calls: Mutex::default(), boot_mode, restored })
    }

    fn calls(&self) -> Vec<String> {
        self.observed_calls.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidEmulatorLaunching for RecordingEmulatorLauncher {
    async fn launch(
        &self,
        executable_path: &Path,
        avd_name: &str,
        cold_boot: bool,
    ) -> trail_base::TrailResult<AndroidEmulatorBootMode> {
        self.observed_calls.lock().unwrap().push(format!(
            "{}|{avd_name}{}",
            executable_path.display(),
            if cold_boot { "|cold" } else { "" }
        ));
        Ok(if cold_boot { AndroidEmulatorBootMode::Cold } else { self.boot_mode })
    }

    async fn restored_snapshot(&self, _avd_name: &str) -> Option<bool> {
        Some(self.restored)
    }
}

/// What `emu kill` does, per call: the first entries answer the first calls.
#[derive(Debug, Clone, Copy)]
enum Kill {
    Works,
    FailsWhileGoingDown,
    FailsAndStays,
}

/// Finds a process to end: the guest is off after it.
struct EndingEmulatorLauncher(Arc<StopProviderCommandExecutor>);

#[async_trait]
impl AndroidEmulatorLaunching for EndingEmulatorLauncher {
    async fn launch(&self, _: &Path, _: &str, _: bool) -> trail_base::TrailResult<AndroidEmulatorBootMode> {
        Ok(AndroidEmulatorBootMode::Cold)
    }

    async fn end_process(&self, _avd_name: &str, _grace: Duration) -> bool {
        self.0.state.lock().unwrap().stopped = true;
        true
    }
}

/// Its Emulator closes as soon as it starts.
struct ClosingEmulatorLauncher;

#[async_trait]
impl AndroidEmulatorLaunching for ClosingEmulatorLauncher {
    async fn launch(&self, _: &Path, _: &str, _: bool) -> trail_base::TrailResult<AndroidEmulatorBootMode> {
        Ok(AndroidEmulatorBootMode::Cold)
    }

    async fn closed_early(&self, _avd_name: &str) -> bool {
        true
    }
}

/// Starts `guest` on every launch; a cold boot answers again.
struct RelaunchingEmulatorLauncher {
    launcher: Arc<RecordingEmulatorLauncher>,
    guest: Arc<StopProviderCommandExecutor>,
}

#[async_trait]
impl AndroidEmulatorLaunching for RelaunchingEmulatorLauncher {
    async fn launch(
        &self,
        executable_path: &Path,
        avd_name: &str,
        cold_boot: bool,
    ) -> trail_base::TrailResult<AndroidEmulatorBootMode> {
        {
            let mut state = self.guest.state.lock().unwrap();
            state.stopped = false;
            state.hung &= !cold_boot;
        }
        self.launcher.launch(executable_path, avd_name, cold_boot).await
    }

    async fn restored_snapshot(&self, avd_name: &str) -> Option<bool> {
        self.launcher.restored_snapshot(avd_name).await
    }
}

struct StopState {
    stopped: bool,
    /// adb answers, Android does not.
    hung: bool,
    observed_arguments: Vec<Vec<String>>,
    kills: Vec<Kill>,
}

struct StopProviderCommandExecutor {
    boot_complete: bool,
    save_answer: &'static str,
    state: Mutex<StopState>,
}

impl StopProviderCommandExecutor {
    fn new(boot_complete: bool, kills: &[Kill]) -> Arc<Self> {
        Self::answering(boot_complete, kills, "OK\n")
    }

    /// `save_answer` is what the Emulator's console says to a snapshot save.
    fn answering(boot_complete: bool, kills: &[Kill], save_answer: &'static str) -> Arc<Self> {
        Arc::new(Self {
            boot_complete,
            save_answer,
            state: Mutex::new(StopState {
                stopped: false,
                hung: false,
                observed_arguments: Vec::new(),
                kills: kills.to_vec(),
            }),
        })
    }

    fn hung(kills: &[Kill]) -> Arc<Self> {
        let executor = Self::new(true, kills);
        executor.state.lock().unwrap().hung = true;
        executor
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.state.lock().unwrap().observed_arguments.clone()
    }
}

impl CommandRunner for StopProviderCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut state = self.state.lock().unwrap();
        state.observed_arguments.push(command.arguments.clone());
        if command.arguments == snapshot_save() {
            return output(self.save_answer);
        }
        match words(&command).as_slice() {
            ["-list-avds"] => output("Pixel_API_36\n"),
            ["devices", "-l"] => output(if state.stopped { DEVICES_HEADER } else { DEVICES_RUNNING }),
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Pixel_API_36\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed" | "dev.bootcomplete"] => {
                output(if self.boot_complete { "1\n" } else { "0\n" })
            }
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"] => {
                output(&format!("{BOOT_ID}\n"))
            }
            ["-s", "emulator-5554", "emu", "kill"] => {
                let kill = if state.kills.is_empty() { Kill::Works } else { state.kills.remove(0) };
                match kill {
                    Kill::Works => {
                        state.stopped = true;
                        output("OK\n")
                    }
                    Kill::FailsWhileGoingDown => {
                        state.stopped = true;
                        failure(1, "error: closed\n")
                    }
                    Kill::FailsAndStays => failure(1, "error: device offline\n"),
                }
            }
            ["-s", "emulator-5554", "shell", "am", "force-stop", _] if state.hung => {
                Err(CommandError::new(CommandErrorKind::TimedOut, &command, None))
            }
            _ => unexpected(&command, "Unexpected Android stop command."),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RebootPhase {
    Running,
    OldStillUp,
    Gone,
    Booting,
    Rebooted,
}

struct RebootState {
    rebooted: bool,
    post_reboot_lists: usize,
    phase: RebootPhase,
    observed_arguments: Vec<Vec<String>>,
}

/// A guest that reboots: right after `reboot` adb still reports the old boot once, then loses the
/// device, then reports it booting, and finally completed with a new `boot_id`.
struct RebootProviderCommandExecutor {
    state: Mutex<RebootState>,
}

impl RebootProviderCommandExecutor {
    const OLD_BOOT: &'static str = BOOT_ID;
    const NEW_BOOT: &'static str = "87654321-4321-4321-8321-cba987654321";

    fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(RebootState {
                rebooted: false,
                post_reboot_lists: 0,
                phase: RebootPhase::Running,
                observed_arguments: Vec::new(),
            }),
        })
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.state.lock().unwrap().observed_arguments.clone()
    }

    fn post_reboot_device_lists(&self) -> usize {
        self.state.lock().unwrap().post_reboot_lists
    }
}

impl CommandRunner for RebootProviderCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut state = self.state.lock().unwrap();
        state.observed_arguments.push(command.arguments.clone());
        match words(&command).as_slice() {
            ["-list-avds"] => output("Pixel_API_36\n"),
            ["devices", "-l"] => {
                if state.rebooted {
                    state.post_reboot_lists += 1;
                    state.phase = match state.post_reboot_lists {
                        1 => RebootPhase::OldStillUp,
                        2 => RebootPhase::Gone,
                        3 => RebootPhase::Booting,
                        _ => RebootPhase::Rebooted,
                    };
                }
                output(if state.phase == RebootPhase::Gone { DEVICES_HEADER } else { DEVICES_RUNNING })
            }
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Pixel_API_36\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed" | "dev.bootcomplete"] => {
                output(if state.phase == RebootPhase::Booting { "0\n" } else { "1\n" })
            }
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"] => output(&format!(
                "{}\n",
                if state.phase == RebootPhase::Rebooted { Self::NEW_BOOT } else { Self::OLD_BOOT }
            )),
            ["-s", "emulator-5554", "reboot"] => {
                state.rebooted = true;
                output("")
            }
            _ => unexpected(&command, "Unexpected Android reboot command."),
        }
    }
}

struct TalkBackRestoreCommandExecutor {
    observed_arguments: Mutex<Vec<Vec<String>>>,
}

impl TalkBackRestoreCommandExecutor {
    fn new() -> Arc<Self> {
        Arc::new(Self { observed_arguments: Mutex::default() })
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.observed_arguments.lock().unwrap().clone()
    }
}

impl CommandRunner for TalkBackRestoreCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.observed_arguments.lock().unwrap().push(command.arguments.clone());
        match words(&command).as_slice() {
            ["-list-avds"] => output("Pixel_API_36\n"),
            ["devices", "-l"] => output(DEVICES_RUNNING),
            ["-s", "emulator-5554", "emu", "avd", "name"] => output("Pixel_API_36\nOK\n"),
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed" | "dev.bootcomplete"] => output("1\n"),
            _ => output(""),
        }
    }
}
