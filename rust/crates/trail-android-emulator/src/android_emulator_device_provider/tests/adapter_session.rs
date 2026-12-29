use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::watch;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_android::tooling::{HostTool, HostToolResolution, HostToolSource, ResolvedHostTool};
use trail_android_runner::{
    AndroidRunnerArtifact, AndroidRunnerArtifactError, AndroidRunnerArtifactIdentities, AndroidRunnerArtifactInputs,
    AndroidRunnerArtifactManifest, AndroidRunnerArtifactMaterializing, AndroidRunnerInstallOutcome,
    AndroidRunnerInstallReceipt, AndroidRunnerInstallTarget, AndroidRunnerInstallerError, AndroidRunnerInstalling,
    AndroidRunnerLaunchContext, AndroidRunnerLaunchError, AndroidRunnerOutputConnection, AndroidRunnerProcessExecuting,
    AndroidRunnerProcessResult, AndroidRunnerProcessSupervisor, AndroidRunnerRecoverableConnection,
    AndroidRunnerRunningProcess, AndroidRunnerSessionCapabilityConnection, AndroidRunnerSessionCleanup,
    AndroidRunnerSessionOpenRequest, AndroidRunnerSessionOpening,
};
use trail_application::ApplicationContextConnection;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult, capability_of,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceLockConnection, DeviceLockState, DeviceObservedState,
    DeviceRestartInSessionConnection, DiagnosticField, SafeDiagnostic,
};
use trail_runtime::{
    CleanupFailure, DevicePhysicalOrientation, DeviceSessionConnection, GenerationToken, InputConnection,
    PerceptionOutputConnection, PerceptionRequest, PerceptionRole, PlatformActionResult, PlatformInputActionRequest,
    PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry, ScreenOutputConnection, ScreenPixelSize,
    ScreenRect, SessionReadiness, SessionTeardownReport,
};
use trail_session::{RuntimePolicy, SessionAdapter};
use uuid::Uuid;

use crate::{AndroidEmulatorAdapter, AndroidEmulatorAdapterParts, AndroidEmulatorConfiguration};

const BOOT_IDENTITY: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
const UNLOCK_POLL_NANOSECONDS: u64 = 5_000_000;

fn token(device_id: &DeviceId, ordinal: u64, session_id: &str) -> GenerationToken {
    GenerationToken {
        daemon_boot_id: "daemon-1".into(),
        device_id: device_id.clone(),
        boot_identity: BOOT_IDENTITY.into(),
        ordinal,
        session_id: session_id.into(),
    }
}

struct AdapterFixture {
    device: DeviceDescriptor,
    token: GenerationToken,
    command_executor: Arc<AdapterCommandExecutor>,
    materializer: Arc<AdapterArtifactMaterializer>,
    installer: Arc<AdapterInstaller>,
    process_executor: Arc<AdapterProcessExecutor>,
    opener: Arc<AdapterSessionOpener>,
    clock: Arc<FakeRuntimeClock>,
    adapter: Arc<AndroidEmulatorAdapter>,
    _root: TempDir,
}

struct FixtureOptions {
    serials: Vec<&'static str>,
    pid_absence: Vec<bool>,
    user_storage: Option<Vec<&'static str>>,
    opener_outcomes: Vec<AdapterOpenOutcome>,
}

impl Default for FixtureOptions {
    fn default() -> Self {
        Self {
            serials: vec!["emulator-5554"],
            pid_absence: Vec::new(),
            user_storage: None,
            opener_outcomes: vec![AdapterOpenOutcome::Connection(FakeRecoverableConnection::new())],
        }
    }
}

impl AdapterFixture {
    fn new(options: FixtureOptions) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap();
        let mut init =
            DeviceDescriptorInit::new(device_id.clone(), "Pixel API 36", "Android", DeviceObservedState::Started, 1);
        init.boot_identity = Some(BOOT_IDENTITY.to_owned());
        init.session_readiness = SessionReadiness::Ready;
        let device = DeviceDescriptor::new(init).unwrap();
        let command_executor =
            Arc::new(AdapterCommandExecutor::new(options.serials, options.pid_absence, options.user_storage));
        let materializer = Arc::new(AdapterArtifactMaterializer::default());
        let installer = Arc::new(AdapterInstaller::default());
        let process_executor = Arc::new(AdapterProcessExecutor::default());
        let opener = Arc::new(AdapterSessionOpener {
            outcomes: Mutex::new(options.opener_outcomes),
            open_count: AtomicUsize::new(0),
        });
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let tool = |tool, path: &str| ResolvedHostTool {
            tool,
            executable_path: path.into(),
            source: HostToolSource::ExplicitOverride,
            search_attempts: Vec::new(),
        };
        let tools = HostToolResolution {
            adb: tool(HostTool::Adb, "/sdk/platform-tools/adb"),
            emulator: tool(HostTool::Emulator, "/sdk/emulator/emulator"),
        };
        let root = TempDir::new().unwrap();
        let mut configuration = AndroidEmulatorConfiguration::new(root.path(), root.path(), root.path());
        configuration.unlock_poll_interval_nanoseconds = UNLOCK_POLL_NANOSECONDS;
        let mut parts =
            AndroidEmulatorAdapterParts::new(configuration, Some(tools), command_executor.clone(), clock.clone());
        parts.avd_directory = root.path().join("avd");
        parts.artifact_materializer = materializer.clone();
        parts.installer = installer.clone();
        parts.process_supervisor = Arc::new(AndroidRunnerProcessSupervisor::new(
            process_executor.clone(),
            command_executor.clone(),
            clock.clone(),
        ));
        parts.session_opener = opener.clone();
        Self {
            token: token(&device_id, 1, "session-1"),
            device,
            command_executor,
            materializer,
            installer,
            process_executor,
            opener,
            clock,
            adapter: AndroidEmulatorAdapter::from_parts(parts),
            _root: root,
        }
    }

    async fn create_session(&self) -> Result<Arc<dyn DeviceSessionConnection>, trail_runtime::SessionSetupFailure> {
        self.adapter.create_session(&self.device, &self.token, &RuntimePolicy::DEFAULT).await
    }

    /// Moves the clock one unlock poll after letting every task run; a sleep that parks after a
    /// step waits for the next one.
    async fn step(&self) {
        for _ in 0..20 {
            tokio::task::yield_now().await;
        }
        self.clock.advance_by(UNLOCK_POLL_NANOSECONDS);
    }
}

/// A mismatched generation token is rejected before any external I/O.
#[tokio::test]
async fn token_mismatch_performs_no_io() {
    let fixture = AdapterFixture::new(FixtureOptions::default());
    let wrong_device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Other_AVD").unwrap();
    let wrong_token = token(&wrong_device_id, 1, "session-wrong");

    let failure = fixture
        .adapter
        .create_session(&fixture.device, &wrong_token, &RuntimePolicy::DEFAULT)
        .await
        .err()
        .expect("Expected a mismatched generation token to fail.");
    assert_eq!(failure.error.code, TrailErrorCode::InvalidArgument);
    assert!(failure.resource_absence_proven);

    assert!(fixture.command_executor.commands().is_empty());
    assert_eq!(fixture.materializer.call_count(), 0);
    assert_eq!(fixture.installer.install_count(), 0);
    assert_eq!(fixture.process_executor.start_count(), 0);
    assert_eq!(fixture.opener.open_count(), 0);
}

/// A ready generation is published once, stays warm for pings, and shuts down once.
#[tokio::test]
async fn happy_path_stays_warm_and_shutdown_is_idempotent() {
    let raw_connection = FakeRecoverableConnection::new();
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![AdapterOpenOutcome::Connection(raw_connection.clone())],
        ..FixtureOptions::default()
    });

    let connection = fixture.create_session().await.unwrap();
    assert!(capability_of::<dyn ScreenOutputConnection, _>(&connection).is_some());
    assert!(capability_of::<dyn PerceptionOutputConnection, _>(&connection).is_some());
    assert!(capability_of::<dyn InputConnection, _>(&connection).is_some());
    assert!(capability_of::<dyn ApplicationContextConnection, _>(&connection).is_some());
    connection.ping().await.unwrap();
    connection.ping().await.unwrap();

    let (first, second) = tokio::join!(connection.shutdown(), connection.shutdown());

    assert!(first.resource_absence_proven && second.resource_absence_proven);
    assert_eq!(fixture.materializer.call_count(), 1);
    assert_eq!(fixture.installer.install_count(), 1);
    assert_eq!(fixture.process_executor.start_count(), 1);
    assert_eq!(fixture.opener.open_count(), 1);
    assert_eq!(raw_connection.ping_count(), 2);
    assert_eq!(raw_connection.shutdown_count(), 1);
    assert_eq!(fixture.process_executor.termination_counts().first(), Some(&1));

    let commands = fixture.command_executor.commands();
    let count = |argument: &str| {
        commands.iter().filter(|command| command.arguments.iter().any(|candidate| candidate == argument)).count()
    };
    assert_eq!(count("force-stop"), 2);
    assert_eq!(count("pidof"), 2);
}

/// A changed ADB serial is fenced before the Runner process launches.
#[tokio::test]
async fn serial_change_is_fenced_before_launch() {
    let fixture = AdapterFixture::new(FixtureOptions {
        serials: vec!["emulator-5554", "emulator-5556"],
        ..FixtureOptions::default()
    });

    let failure = fixture.create_session().await.err().expect("Expected an ADB serial change to fail setup.");
    assert_eq!(failure.error.code, TrailErrorCode::DeviceChanged);
    assert!(failure.resource_absence_proven);

    assert_eq!(fixture.materializer.call_count(), 1);
    assert_eq!(fixture.installer.install_count(), 1);
    assert_eq!(fixture.process_executor.start_count(), 0);
    assert_eq!(fixture.opener.open_count(), 0);
    assert!(fixture.command_executor.commands().iter().any(|command| command.arguments.starts_with(&[
        "-s".to_owned(),
        "emulator-5556".to_owned(),
        "emu".to_owned()
    ])));
}

/// A setup failure rolls back the process and releases the generation reservation.
#[tokio::test]
async fn setup_failure_rolls_back_and_allows_retry() {
    let recovered_connection = FakeRecoverableConnection::new();
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![
            AdapterOpenOutcome::Failure(AndroidRunnerLaunchError::Trail(
                TrailError::new(TrailErrorCode::RunnerUnavailable, "Injected open failure.").retryable(true),
            )),
            AdapterOpenOutcome::Connection(recovered_connection.clone()),
        ],
        ..FixtureOptions::default()
    });

    let failure = fixture.create_session().await.err().expect("Expected the injected open failure.");
    assert_eq!(failure.error.code, TrailErrorCode::RunnerUnavailable);
    assert!(failure.resource_absence_proven);

    let retried = fixture.create_session().await.unwrap();
    let report = retried.shutdown().await;

    assert!(report.resource_absence_proven);
    assert_eq!(fixture.process_executor.start_count(), 2);
    assert_eq!(fixture.process_executor.termination_counts(), vec![1, 1]);
    assert_eq!(fixture.opener.open_count(), 2);
    assert_eq!(recovered_connection.shutdown_count(), 1);
}

/// A setup failure that is not a Trail error keeps only its safe type at the Trail boundary.
#[tokio::test]
async fn unknown_setup_failure_preserves_type() {
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![AdapterOpenOutcome::Failure(AndroidRunnerLaunchError::Installer(
            AndroidRunnerInstallerError::ProbeFailed(SafeDiagnostic::new(
                "adapter_test_probe_failed",
                "Injected non-Trail setup failure.",
                vec![DiagnosticField::new("serial", "emulator-5554")],
            )),
        ))],
        ..FixtureOptions::default()
    });

    let failure = fixture.create_session().await.err().expect("Expected the injected unknown setup failure.");
    assert_eq!(failure.error.code, TrailErrorCode::RunnerUnavailable);
    assert!(failure.error.retryable);
    assert_eq!(failure.error.details, vec![TrailErrorDetail::new("errorType", "AndroidRunnerInstallerError")]);
    assert!(failure.resource_absence_proven);
}

/// Uncertain teardown keeps recovery state until absence is proven.
#[tokio::test]
async fn uncertain_teardown_then_recovery() {
    let raw_connection = FakeRecoverableConnection::with_reports(
        SessionTeardownReport::new(
            false,
            vec![CleanupFailure::new(
                "android-runner-channel",
                TrailErrorCode::Timeout,
                "Injected uncertain shutdown.",
            )],
        ),
        SessionTeardownReport::clean(),
    );
    let fixture = AdapterFixture::new(FixtureOptions {
        pid_absence: vec![true, false, true],
        opener_outcomes: vec![AdapterOpenOutcome::Connection(raw_connection.clone())],
        ..FixtureOptions::default()
    });
    let connection = fixture.create_session().await.unwrap();

    // The teardown sees the Runner still there once, then polls again on the clock.
    let shutdown = tokio::spawn({
        let connection = connection.clone();
        async move { connection.shutdown().await }
    });
    while !shutdown.is_finished() {
        fixture.step().await;
    }
    let uncertain = shutdown.await.unwrap();
    assert!(!uncertain.resource_absence_proven);

    let recovered = fixture.adapter.recover_session_absence(&fixture.device.device_id).await;
    let already_recovered = fixture.adapter.recover_session_absence(&fixture.device.device_id).await;

    assert!(recovered.resource_absence_proven);
    assert!(already_recovered.resource_absence_proven);
    assert_eq!(raw_connection.shutdown_count(), 1);
    assert_eq!(raw_connection.recovery_count(), 1);
    // One clean preflight, two probes while teardown observes present -> absent, and one
    // authoritative recovery probe because the channel teardown itself was uncertain.
    assert_eq!(fixture.command_executor.pidof_count(), 4);
}

/// A locked device publishes a Session without a Runner and starts it once after unlock.
#[tokio::test]
async fn locked_device_starts_runner_after_unlock() {
    let raw_connection = FakeRecoverableConnection::new();
    let fixture = AdapterFixture::new(FixtureOptions {
        user_storage: Some(vec!["", "", "", "true"]),
        opener_outcomes: vec![AdapterOpenOutcome::Connection(raw_connection.clone())],
        ..FixtureOptions::default()
    });

    let connection = fixture.create_session().await.unwrap();
    let lock = capability_of::<dyn DeviceLockConnection, _>(&connection).unwrap();
    // Published before the unlock: no Runner, but the Session answers.
    assert_eq!(fixture.opener.open_count(), 0);
    assert_eq!(fixture.process_executor.start_count(), 0);
    assert_eq!(fixture.installer.install_count(), 0);
    connection.ping().await.unwrap();

    for _ in 0..1_000 {
        if lock.device_lock_state().await == DeviceLockState::Unlocked {
            break;
        }
        fixture.step().await;
    }
    assert_eq!(lock.device_lock_state().await, DeviceLockState::Unlocked);
    assert_eq!(fixture.materializer.call_count(), 1);
    assert_eq!(fixture.installer.install_count(), 1);
    assert_eq!(fixture.process_executor.start_count(), 1);
    assert_eq!(fixture.opener.open_count(), 1);
    let output = capability_of::<dyn PerceptionOutputConnection, _>(&connection).unwrap();
    output.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.unwrap();

    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);
    assert_eq!(raw_connection.shutdown_count(), 1);
    assert_eq!(fixture.process_executor.termination_counts().first(), Some(&1));
    // The watcher stopped reading once it saw the unlock.
    assert_eq!(fixture.command_executor.user_storage_read_count(), 4);
}

/// A Session shut down while locked proves absence and never starts a Runner.
#[tokio::test]
async fn locked_shutdown_never_starts_runner() {
    let fixture = AdapterFixture::new(FixtureOptions { user_storage: Some(vec![""]), ..FixtureOptions::default() });
    let connection = fixture.create_session().await.unwrap();
    let lock = capability_of::<dyn DeviceLockConnection, _>(&connection).unwrap();
    assert_eq!(lock.device_lock_state().await, DeviceLockState::Locked);
    let output = capability_of::<dyn PerceptionOutputConnection, _>(&connection).unwrap();
    assert!(output.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.is_err());

    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);
    assert_eq!(fixture.process_executor.start_count(), 0);
    assert_eq!(fixture.opener.open_count(), 0);
    // Absence is still proven for the Runner package.
    assert_eq!(fixture.command_executor.pidof_count(), 1);
    let reads = fixture.command_executor.user_storage_read_count();
    for _ in 0..10 {
        fixture.step().await;
    }
    assert_eq!(fixture.command_executor.user_storage_read_count(), reads);
}

/// A Runner that cannot start after the unlock fails the Session's ping.
#[tokio::test]
async fn runner_failure_after_unlock_fails_ping() {
    let fixture = AdapterFixture::new(FixtureOptions {
        user_storage: Some(vec!["", "true"]),
        opener_outcomes: vec![AdapterOpenOutcome::Failure(AndroidRunnerLaunchError::Trail(
            TrailError::new(TrailErrorCode::RunnerUnavailable, "Injected open failure.").retryable(true),
        ))],
        ..FixtureOptions::default()
    });
    let connection = fixture.create_session().await.unwrap();
    for _ in 0..1_000 {
        if fixture.opener.open_count() == 1 {
            break;
        }
        fixture.step().await;
    }
    assert_eq!(fixture.opener.open_count(), 1);
    let mut failed = false;
    for _ in 0..1_000 {
        if connection.ping().await.is_err_and(|error| error.code == TrailErrorCode::RunnerUnavailable) {
            failed = true;
            break;
        }
        fixture.step().await;
    }
    assert!(failed);
    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);
    assert!(fixture.process_executor.termination_counts().iter().all(|count| *count == 1));
}

/// A restart inside the Session whose `adb reboot` cannot run fails in the Session's own terms,
/// and the Session still proves the Runner gone at shutdown.
#[tokio::test]
async fn restart_whose_reboot_cannot_run_fails_in_session_terms() {
    let fixture = AdapterFixture::new(FixtureOptions::default());
    let connection = fixture.create_session().await.unwrap();
    let restart = capability_of::<dyn DeviceRestartInSessionConnection, _>(&connection).unwrap();

    let error = restart.restart_in_session().await.expect_err("the fake adb cannot run `reboot`");

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.message, "The Android Emulator restart failed.");
    assert!(error.retryable);
    assert!(error.details.is_empty());
    assert!(
        fixture
            .command_executor
            .commands()
            .iter()
            .any(|command| command.arguments.last().is_some_and(|argument| argument == "reboot"))
    );
    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);
}

/// The old AVD port can be another emulator's by the time the Session retires.
/// A Runner stopped before reboot needs no further commands on that port.
#[tokio::test]
async fn restart_retirement_leaves_a_reused_port_alone() {
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
        ],
        ..FixtureOptions::default()
    });
    let connection = fixture.create_session().await.unwrap();
    let restart = capability_of::<dyn DeviceRestartInSessionConnection, _>(&connection).unwrap();
    let error = restart.restart_in_session().await.expect_err("the fake reboot fails after Runner release");
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(fixture.command_executor.pidof_count(), 2);

    let before = fixture.command_executor.commands().len();
    fixture.command_executor.state.lock().unwrap().port_reused = true;
    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);
    let next = token(&fixture.device.device_id, 2, "session-2");
    let session = fixture.adapter.create_session(&fixture.device, &next, &RuntimePolicy::DEFAULT).await.unwrap();
    assert!(session.shutdown().await.resource_absence_proven);
    let commands = fixture.command_executor.commands();
    let stops: Vec<_> = commands[before..]
        .iter()
        .filter(|command| command.arguments.iter().any(|word| word == "force-stop" || word == "pidof"))
        .map(|command| command.arguments[1].as_str())
        .collect();
    assert_eq!(stops, ["emulator-5556"; 4]);
    assert_eq!(fixture.process_executor.termination_counts(), vec![1, 1]);
}

/// Failing to prove the process gone cannot grant the exemption for a completed release.
#[tokio::test]
async fn restart_retirement_keeps_an_unproven_runner_reserved() {
    let fixture = AdapterFixture::new(FixtureOptions::default());
    let connection = fixture.create_session().await.unwrap();
    let restart = capability_of::<dyn DeviceRestartInSessionConnection, _>(&connection).unwrap();
    fixture.command_executor.state.lock().unwrap().probe_unavailable = true;
    let error = restart.restart_in_session().await.expect_err("no absence proof");
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert!(!connection.shutdown().await.resource_absence_proven);
    let before = fixture.command_executor.commands().len();
    fixture.command_executor.state.lock().unwrap().port_reused = true;
    let next = token(&fixture.device.device_id, 2, "session-2");
    let failure = fixture.adapter.create_session(&fixture.device, &next, &RuntimePolicy::DEFAULT).await.err().unwrap();
    assert_eq!(failure.error.code, TrailErrorCode::RunnerUnavailable);
    let commands = fixture.command_executor.commands();
    assert!(!commands[before..].iter().any(|command| command.arguments.iter().any(|word| word == "force-stop")));
    assert_eq!(fixture.process_executor.start_count(), 1);
}

/// A launch cannot slip between proving absence and recording the release. A later
/// launch on the next boot owns its own shutdown even though the Session is the same.
#[tokio::test]
async fn restart_retirement_fences_a_launch_until_the_preceding_release_finishes() {
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
        ],
        ..FixtureOptions::default()
    });
    let adapter = &fixture.adapter;
    let adb = adapter.tools.as_ref().unwrap().adb.executable_path.clone();
    let cleanup = Arc::new(AndroidRunnerSessionCleanup::new(
        &adb,
        "emulator-5554",
        fixture.token.clone(),
        adapter.process_supervisor.clone(),
        adapter.state.clone(),
        Duration::from_secs(1),
    ));
    let mut context = AndroidRunnerLaunchContext {
        device_id: fixture.device.device_id.clone(),
        token: fixture.token.clone(),
        boot_identity: BOOT_IDENTITY.to_owned(),
        policy: RuntimePolicy::DEFAULT,
        adb_path: adb,
        initial_serial: "emulator-5554".into(),
        cleanup: cleanup.clone(),
        launch_identity: None,
    };
    let launcher = adapter.runner_launcher().unwrap();
    launcher.launch(&context).await.unwrap();
    let (probing, started) = tokio::sync::oneshot::channel();
    let (finish, resume) = tokio::sync::oneshot::channel();
    fixture.command_executor.state.lock().unwrap().probe_gate = Some((probing, resume));
    let release = tokio::spawn({
        let cleanup = cleanup.clone();
        async move { cleanup.release_runner().await }
    });
    started.await.unwrap();
    let error = launcher.launch(&context).await.err().expect("release is in progress");
    assert_eq!(error.trail_error().code, TrailErrorCode::SessionStale);
    assert_eq!(fixture.process_executor.start_count(), 1);
    finish.send(()).unwrap();
    assert!(release.await.unwrap().resource_absence_proven);
    assert_eq!(cleanup.runner_boot(), None);

    let new_boot = "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    fixture.command_executor.state.lock().unwrap().boot = new_boot;
    context.boot_identity = new_boot.to_owned();
    launcher.launch(&context).await.unwrap();
    assert_eq!(cleanup.runner_boot().as_deref(), Some(new_boot));
    assert!(cleanup.run().await.resource_absence_proven);
    assert_eq!(fixture.process_executor.termination_counts(), vec![1, 1]);
    assert_eq!(fixture.command_executor.pidof_count(), 4);
}

/// A device that returned from outside forgets its Runner install record once on the next Session.
#[tokio::test]
async fn returned_device_invalidates_installer_once() {
    let fixture = AdapterFixture::new(FixtureOptions {
        opener_outcomes: vec![
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
            AdapterOpenOutcome::Connection(FakeRecoverableConnection::new()),
        ],
        ..FixtureOptions::default()
    });

    fixture.adapter.device_returned(&fixture.device.device_id).await;
    let first = fixture.create_session().await.unwrap();
    first.shutdown().await;
    assert_eq!(fixture.installer.invalidated_serials(), vec!["emulator-5554"]);

    let second_token = token(&fixture.device.device_id, 2, "session-2");
    let second = fixture.adapter.create_session(&fixture.device, &second_token, &RuntimePolicy::DEFAULT).await.unwrap();
    second.shutdown().await;
    assert_eq!(fixture.installer.invalidated_serials(), vec!["emulator-5554"]);
}

struct CommandState {
    probe_gate: Option<(tokio::sync::oneshot::Sender<()>, tokio::sync::oneshot::Receiver<()>)>,
    boot: &'static str,
    port_reused: bool,
    probe_unavailable: bool,
    pid_absence: Vec<bool>,
    /// `sys.user.0.ce_available` answers in order, the last repeating; `None` fails the read (the
    /// launch then goes ahead, as before the lock was known).
    user_storage: Option<Vec<String>>,
    device_list_count: usize,
    commands: Vec<AndroidCommand>,
    pidof_count: usize,
    user_storage_read_count: usize,
}

struct AdapterCommandExecutor {
    serials: Vec<String>,
    state: Mutex<CommandState>,
}

impl AdapterCommandExecutor {
    fn new(serials: Vec<&str>, pid_absence: Vec<bool>, user_storage: Option<Vec<&str>>) -> Self {
        Self {
            serials: serials.into_iter().map(str::to_owned).collect(),
            state: Mutex::new(CommandState {
                probe_gate: None,
                boot: BOOT_IDENTITY,
                port_reused: false,
                probe_unavailable: false,
                pid_absence,
                user_storage: user_storage.map(|answers| answers.into_iter().map(str::to_owned).collect()),
                device_list_count: 0,
                commands: Vec::new(),
                pidof_count: 0,
                user_storage_read_count: 0,
            }),
        }
    }

    fn commands(&self) -> Vec<AndroidCommand> {
        self.state.lock().unwrap().commands.clone()
    }

    fn pidof_count(&self) -> usize {
        self.state.lock().unwrap().pidof_count
    }

    fn user_storage_read_count(&self) -> usize {
        self.state.lock().unwrap().user_storage_read_count
    }
}

fn success(output: impl Into<String>) -> Result<CommandResult, CommandError> {
    Ok(CommandResult {
        termination: CommandTermination::Exited(0),
        standard_output: output.into(),
        standard_error: String::new(),
    })
}

impl CommandRunner for AdapterCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let has = |argument: &str| command.arguments.iter().any(|candidate| candidate == argument);
        if has("pidof") {
            let gate = self.state.lock().unwrap().probe_gate.take();
            if let Some((probing, resume)) = gate {
                probing.send(()).unwrap();
                resume.await.unwrap();
            }
        }
        let mut state = self.state.lock().unwrap();
        state.commands.push(command.clone());
        if command.arguments == ["devices", "-l"] {
            if state.port_reused {
                return success(
                    "List of devices attached\nemulator-5554 device transport_id:2\nemulator-5556 device transport_id:3\n",
                );
            }
            let serial = &self.serials[state.device_list_count.min(self.serials.len() - 1)];
            state.device_list_count += 1;
            return success(format!("List of devices attached\n{serial} device transport_id:1\n"));
        }
        if has("emu") && has("avd") && has("name") {
            if state.port_reused && has("emulator-5554") {
                return success("Other_AVD\nOK\n");
            }
            return success("Pixel_API_36\nOK\n");
        }
        if has("getprop") && has("sys.boot_completed") {
            return success("1\n");
        }
        if has("getprop") && has("sys.user.0.ce_available") && state.user_storage.is_some() {
            state.user_storage_read_count += 1;
            let answers = state.user_storage.as_mut().expect("checked above");
            let answer = if answers.len() > 1 { answers.remove(0) } else { answers[0].clone() };
            return success(format!("{answer}\n"));
        }
        if has("cat") && has("/proc/sys/kernel/random/boot_id") {
            return success(format!("{}\n", state.boot));
        }
        if has("force-stop") {
            return success("");
        }
        if has("pidof") {
            state.pidof_count += 1;
            if state.probe_unavailable {
                return Err(CommandError::new(CommandErrorKind::SubprocessFailed, &command, None));
            }
            let absent = if state.pid_absence.is_empty() { true } else { state.pid_absence.remove(0) };
            return Ok(CommandResult {
                termination: CommandTermination::Exited(if absent { 1 } else { 0 }),
                standard_output: if absent { String::new() } else { "8842\n".to_owned() },
                standard_error: String::new(),
            });
        }
        Err(CommandError::new(
            CommandErrorKind::SubprocessFailed,
            &command,
            Some(format!("Unexpected adapter test command: {}", command.arguments.join(" "))),
        ))
    }
}

#[derive(Default)]
struct AdapterArtifactMaterializer {
    call_count: AtomicUsize,
}

impl AdapterArtifactMaterializer {
    fn call_count(&self) -> usize {
        self.call_count.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidRunnerArtifactMaterializing for AdapterArtifactMaterializer {
    async fn materialize(
        &self,
        inputs: AndroidRunnerArtifactInputs,
    ) -> Result<AndroidRunnerArtifact, AndroidRunnerArtifactError> {
        self.call_count.fetch_add(1, Ordering::SeqCst);
        let identities = AndroidRunnerArtifactIdentities::approved();
        Ok(AndroidRunnerArtifact::new(
            &inputs.cache_directory,
            AndroidRunnerArtifactManifest {
                format_version: AndroidRunnerArtifactManifest::CURRENT_FORMAT_VERSION,
                artifact_generation: "artifact-1".to_owned(),
                build_identity: "build-1".to_owned(),
                application_id: identities.application_id,
                instrumentation_runner: identities.instrumentation_runner,
                metadata_provider_authority: identities.metadata_provider_authority,
                protocol_major: identities.protocol_major,
                protocol_minor: identities.protocol_minor,
                version_code: 1,
                version_name: "1.0".to_owned(),
                apk: "runner.apk".to_owned(),
                apk_sha256: "a".repeat(64),
            },
            "cache-1",
            Vec::new(),
        ))
    }
}

#[derive(Default)]
struct AdapterInstaller {
    install_count: AtomicUsize,
    invalidated_serials: Mutex<Vec<String>>,
}

impl AdapterInstaller {
    fn install_count(&self) -> usize {
        self.install_count.load(Ordering::SeqCst)
    }

    fn invalidated_serials(&self) -> Vec<String> {
        self.invalidated_serials.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidRunnerInstalling for AdapterInstaller {
    async fn ensure_installed(
        &self,
        artifact: &AndroidRunnerArtifact,
        target: &AndroidRunnerInstallTarget,
        _adb_executable: &std::path::Path,
        _timeout: Duration,
        _force_reinstall: bool,
    ) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError> {
        self.install_count.fetch_add(1, Ordering::SeqCst);
        Ok(AndroidRunnerInstallReceipt {
            target: target.clone(),
            artifact_generation: artifact.manifest.artifact_generation.clone(),
            version_code: artifact.manifest.version_code,
            outcome: AndroidRunnerInstallOutcome::Installed,
        })
    }

    async fn invalidate(&self, serial: &str) {
        self.invalidated_serials.lock().unwrap().push(serial.to_owned());
    }
}

enum AdapterOpenOutcome {
    Connection(Arc<FakeRecoverableConnection>),
    Failure(AndroidRunnerLaunchError),
}

struct AdapterSessionOpener {
    outcomes: Mutex<Vec<AdapterOpenOutcome>>,
    open_count: AtomicUsize,
}

impl AdapterSessionOpener {
    fn open_count(&self) -> usize {
        self.open_count.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidRunnerSessionOpening for AdapterSessionOpener {
    async fn open(
        &self,
        _request: AndroidRunnerSessionOpenRequest<'_>,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        self.open_count.fetch_add(1, Ordering::SeqCst);
        let mut outcomes = self.outcomes.lock().unwrap();
        if outcomes.is_empty() {
            return Err(TrailError::new(TrailErrorCode::Internal, "Missing adapter opener outcome.").into());
        }
        match outcomes.remove(0) {
            AdapterOpenOutcome::Connection(connection) => Ok(connection),
            AdapterOpenOutcome::Failure(error) => Err(error),
        }
    }
}

#[derive(Default)]
struct AdapterProcessExecutor {
    processes: Mutex<Vec<Arc<AdapterRunningProcess>>>,
}

impl AdapterProcessExecutor {
    fn start_count(&self) -> usize {
        self.processes.lock().unwrap().len()
    }

    fn termination_counts(&self) -> Vec<usize> {
        self.processes.lock().unwrap().iter().map(|process| process.termination_count()).collect()
    }
}

impl AndroidRunnerProcessExecuting for AdapterProcessExecutor {
    fn start(&self, _command: AndroidCommand) -> Arc<dyn AndroidRunnerRunningProcess> {
        let process = Arc::new(AdapterRunningProcess::new());
        self.processes.lock().unwrap().push(process.clone());
        process
    }
}

/// A Runner process that runs until it is terminated, then reports SIGINT.
struct AdapterRunningProcess {
    identity: Uuid,
    result: watch::Sender<Option<CommandResult>>,
    terminations: AtomicUsize,
}

impl AdapterRunningProcess {
    fn new() -> Self {
        Self { identity: Uuid::new_v4(), result: watch::Sender::new(None), terminations: AtomicUsize::new(0) }
    }

    fn termination_count(&self) -> usize {
        self.terminations.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidRunnerRunningProcess for AdapterRunningProcess {
    fn identity(&self) -> Uuid {
        self.identity
    }

    async fn wait(&self) -> AndroidRunnerProcessResult {
        let mut result = self.result.subscribe();
        let ended = result.wait_for(Option::is_some).await.expect("the sender lives with the process");
        Ok(ended.clone().expect("waited for a result"))
    }

    async fn wait_until_terminal(&self) {
        // Best effort, as the supervisor's observer is: cancellation is not absence proof.
        let _ended = self.wait().await;
    }

    async fn terminate(&self) -> Option<CommandResult> {
        let terminal = CommandResult {
            termination: CommandTermination::Signaled(2),
            standard_output: String::new(),
            standard_error: String::new(),
        };
        self.result.send_if_modified(|result| {
            if result.is_some() {
                return false;
            }
            self.terminations.fetch_add(1, Ordering::SeqCst);
            *result = Some(terminal);
            true
        });
        self.result.borrow().clone()
    }
}

#[derive(Default)]
struct RecoverableCounts {
    ping: usize,
    shutdown: usize,
    recovery: usize,
}

struct FakeRecoverableConnection {
    shutdown_report: SessionTeardownReport,
    recovery_report: SessionTeardownReport,
    counts: Mutex<RecoverableCounts>,
}

impl FakeRecoverableConnection {
    fn new() -> Arc<Self> {
        Self::with_reports(SessionTeardownReport::clean(), SessionTeardownReport::clean())
    }

    fn with_reports(shutdown_report: SessionTeardownReport, recovery_report: SessionTeardownReport) -> Arc<Self> {
        Arc::new(Self { shutdown_report, recovery_report, counts: Mutex::default() })
    }

    fn ping_count(&self) -> usize {
        self.counts.lock().unwrap().ping
    }

    fn shutdown_count(&self) -> usize {
        self.counts.lock().unwrap().shutdown
    }

    fn recovery_count(&self) -> usize {
        self.counts.lock().unwrap().recovery
    }

    fn geometry() -> TrailResult<ScreenGeometry> {
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 100.0, 200.0)?,
            Some(ScreenPixelSize::new(200, 400)?),
            2.0,
            Some(DevicePhysicalOrientation::Portrait),
            None,
            None,
        )
    }
}

impl Capabilities for FakeRecoverableConnection {}

#[async_trait]
impl DeviceSessionConnection for FakeRecoverableConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.counts.lock().unwrap().ping += 1;
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.counts.lock().unwrap().shutdown += 1;
        self.shutdown_report.clone()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for FakeRecoverableConnection {
    async fn recover_absence(&self) -> SessionTeardownReport {
        self.counts.lock().unwrap().recovery += 1;
        self.recovery_report.clone()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for FakeRecoverableConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        Self::geometry()
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        let geometry = Self::geometry()?;
        Ok(PlatformPerceptionObservation::new(
            request.application_id,
            geometry,
            vec![PlatformPerceptionNode::new(
                0,
                None,
                PerceptionRole::Application,
                "Application",
                geometry.viewport_in_screen_points,
                true,
            )],
        ))
    }
}

#[async_trait]
impl InputConnection for FakeRecoverableConnection {
    async fn perform_input(&self, _request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
    }
}

impl AndroidRunnerSessionCapabilityConnection for FakeRecoverableConnection {}
