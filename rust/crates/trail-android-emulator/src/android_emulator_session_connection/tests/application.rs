use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android_runner::{
    AndroidRunnerOutputConnection, AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection,
};
use trail_application::{ApplicationConnection, InstalledApplication};
use trail_base::{
    Capabilities, ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult,
    capability_of,
};
use trail_runtime::{
    DeviceSessionConnection, InputConnection, PerceptionRequest, PlatformActionResult, PlatformInputActionRequest,
    PlatformPerceptionObservation, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionTeardownReport,
};

use crate::test_support::{NoRunnerProcessExecutor, session_cleanup};
use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts};

fn make_connection(command_runner: Arc<ConnectionApplicationCommandExecutor>) -> Arc<AndroidEmulatorSessionConnection> {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap();
    let parts = AndroidEmulatorSessionConnectionParts::new(
        Some(Arc::new(ApplicationRawConnection)),
        session_cleanup(&device_id, Arc::new(NoRunnerProcessExecutor)),
        "adb",
        "emulator-5554",
        1_000_000_000,
        command_runner,
        ContinuousRuntimeClock::shared(),
    );
    AndroidEmulatorSessionConnection::new(parts)
}

fn application_of(connection: &Arc<AndroidEmulatorSessionConnection>) -> Arc<dyn ApplicationConnection> {
    let erased: Arc<dyn DeviceSessionConnection> = connection.clone();
    capability_of::<dyn ApplicationConnection, _>(&erased).expect("The Session offers Application.")
}

async fn wait_until_shutdown_begins(connection: &AndroidEmulatorSessionConnection) {
    while !connection.has_begun_shutdown_for_testing() {
        tokio::task::yield_now().await;
    }
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
}

/// The Android Session exposes Application and delegates list plus mutation to ADB.
#[tokio::test]
async fn conformance_and_delegation() {
    let executor = ConnectionApplicationCommandExecutor::new(false);
    let connection = make_connection(executor.clone());
    let application = application_of(&connection);

    let applications = application.list_installed_applications().await.unwrap();
    application.terminate_application("com.example.app").await.unwrap();

    let expected = InstalledApplication::new("com.example.app", "com.example.app", false, None, None, None).unwrap();
    assert_eq!(applications, vec![expected]);
    let invocations = executor.invocations();
    let has =
        |command: &AndroidCommand, argument: &str| command.arguments.iter().any(|candidate| candidate == argument);
    assert!(invocations.iter().any(|command| {
        command.executable.as_os_str() == "adb" && has(command, "query-activities") && has(command, "--components")
    }));
    assert!(invocations.iter().any(|command| {
        command.executable.as_os_str() == "adb" && has(command, "force-stop") && has(command, "com.example.app")
    }));
}

/// Shutdown rejects a new Application operation.
#[tokio::test]
async fn shutdown_rejects_new_application_operation() {
    let executor = ConnectionApplicationCommandExecutor::new(false);
    let connection = make_connection(executor.clone());
    let application = application_of(&connection);

    let report = connection.shutdown().await;
    assert!(report.resource_absence_proven);

    let error = application
        .list_installed_applications()
        .await
        .expect_err("Expected shutdown to reject a new Application admission.");
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert!(executor.invocations().is_empty());
}

/// Shutdown drains an admitted ADB Application operation before completing.
#[tokio::test]
async fn shutdown_waits_for_admitted_application_operation() {
    let executor = ConnectionApplicationCommandExecutor::new(true);
    let connection = make_connection(executor.clone());
    let application = application_of(&connection);
    let completed = Arc::new(AtomicBool::new(false));

    let operation_task = tokio::spawn(async move { application.terminate_application("com.example.app").await });
    executor.command_started.notified().await;
    let shutdown_task = tokio::spawn({
        let (connection, completed) = (connection.clone(), completed.clone());
        async move {
            let report = connection.shutdown().await;
            completed.store(true, Ordering::SeqCst);
            report
        }
    });
    wait_until_shutdown_begins(&connection).await;

    assert!(!completed.load(Ordering::SeqCst));

    executor.command_released.notify_one();
    operation_task.await.unwrap().unwrap();
    let report = shutdown_task.await.unwrap();

    assert!(report.resource_absence_proven);
    assert!(completed.load(Ordering::SeqCst));
}

struct ConnectionApplicationCommandExecutor {
    block_first_command: bool,
    has_blocked_command: AtomicBool,
    command_started: Notify,
    command_released: Notify,
    invocations: Mutex<Vec<AndroidCommand>>,
}

impl ConnectionApplicationCommandExecutor {
    fn new(block_first_command: bool) -> Arc<Self> {
        Arc::new(Self {
            block_first_command,
            has_blocked_command: AtomicBool::new(false),
            command_started: Notify::new(),
            command_released: Notify::new(),
            invocations: Mutex::default(),
        })
    }

    fn invocations(&self) -> Vec<AndroidCommand> {
        self.invocations.lock().unwrap().clone()
    }

    fn result(command: &AndroidCommand) -> CommandResult {
        let has = |argument: &str| command.arguments.iter().any(|candidate| candidate == argument);
        let output = if has("query-activities") {
            "com.example.app/com.example.app.MainActivity\n"
        } else if has("packages") && has("-3") {
            "package:com.example.app\n"
        } else if has("path") && has("com.example.app") {
            "package:/data/app/com.example.app/base.apk\n"
        } else {
            ""
        };
        CommandResult {
            termination: CommandTermination::Exited(0),
            standard_output: output.to_owned(),
            standard_error: String::new(),
        }
    }
}

impl CommandRunner for ConnectionApplicationCommandExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.invocations.lock().unwrap().push(command.clone());
        if self.block_first_command && !self.has_blocked_command.swap(true, Ordering::SeqCst) {
            self.command_started.notify_one();
            self.command_released.notified().await;
        }
        Ok(Self::result(&command))
    }
}

struct ApplicationRawConnection;

fn unused() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Unused test capability.")
}

impl Capabilities for ApplicationRawConnection {}

#[async_trait]
impl DeviceSessionConnection for ApplicationRawConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for ApplicationRawConnection {
    async fn recover_absence(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for ApplicationRawConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 2.0, 3.0)?,
            Some(ScreenPixelSize::new(2, 3)?),
            1.0,
            None,
            None,
            None,
        )
    }

    async fn capture_perception(&self, _request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        Err(unused())
    }
}

#[async_trait]
impl InputConnection for ApplicationRawConnection {
    async fn perform_input(&self, _request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        Err(unused())
    }
}

impl AndroidRunnerSessionCapabilityConnection for ApplicationRawConnection {}
