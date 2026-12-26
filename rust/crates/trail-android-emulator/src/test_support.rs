//! Fakes the tests of this crate share.

use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// adb in front of a booted guest with no Runner process: `dumpsys display` reports one portrait
/// panel, the boot is complete, `pidof` finds nothing and every other command succeeds silently.
#[derive(Default)]
pub(crate) struct LockedADBExecutor {
    commands: Mutex<Vec<AndroidCommand>>,
}

impl LockedADBExecutor {
    pub(crate) fn count(&self, containing: &str) -> usize {
        locked(&self.commands)
            .iter()
            .filter(|command| command.arguments.iter().any(|argument| argument == containing))
            .count()
    }
}

impl CommandRunner for LockedADBExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let arguments = command.arguments.clone();
        locked(&self.commands).push(command);
        let has = |argument: &str| arguments.iter().any(|candidate| candidate == argument);
        let output = if has("dumpsys") && has("display") {
            "  mOverrideDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0\", real 1080 x 2400, rotation 0, density 420 (420.0 x 420.0) dpi}".to_owned()
        } else if has("sys.boot_completed") {
            "1\n".to_owned()
        } else if has("pidof") {
            return Ok(CommandResult {
                termination: CommandTermination::Exited(1),
                standard_output: String::new(),
                standard_error: String::new(),
            });
        } else {
            String::new()
        };
        Ok(CommandResult {
            termination: CommandTermination::Exited(0),
            standard_output: output,
            standard_error: String::new(),
        })
    }
}

/// adb where `pidof` finds no Runner process and every other command succeeds silently: the
/// cleanup of a generation whose Runner is already gone.
pub(crate) struct NoRunnerProcessExecutor;

impl CommandRunner for NoRunnerProcessExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let pidof = command.arguments.iter().any(|argument| argument == "pidof");
        Ok(CommandResult {
            termination: CommandTermination::Exited(if pidof { 1 } else { 0 }),
            standard_output: String::new(),
            standard_error: String::new(),
        })
    }
}

/// A clock whose every sleep moves time to its deadline at once: a polling loop runs its whole
/// schedule, in order, with no real waiting. Only for code that paces itself by sleeping and
/// reading the time; a race against a sleep would lose at once.
#[derive(Default)]
pub(crate) struct AutoAdvancingClock {
    now: Mutex<u64>,
}

#[async_trait::async_trait]
impl trail_base::RuntimeClock for AutoAdvancingClock {
    fn now(&self) -> u64 {
        *locked(&self.now)
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        {
            let mut now = locked(&self.now);
            *now = (*now).max(deadline_nanoseconds);
        }
        tokio::task::yield_now().await;
    }
}

/// A hub with no stream: the locked Session's input goes over the Emulator's gRPC, never the hub.
#[derive(Default)]
pub(crate) struct NoStreamHub {
    declared: Mutex<Vec<trail_runtime::ScreenGeometry>>,
}

#[async_trait::async_trait]
impl trail_android_stream::AndroidScreenStreamHubbing for NoStreamHub {
    fn open_screen_stream(
        &self,
        geometry: trail_runtime::ScreenGeometry,
    ) -> trail_base::TrailResult<std::sync::Arc<dyn trail_stream::PlatformScreenStreamSubscription>> {
        locked(&self.declared).push(geometry);
        Err(trail_base::TrailError::new(trail_base::TrailErrorCode::CapabilityUnavailable, "Fake hub has no stream."))
    }

    fn open_visual_observation(
        &self,
        _geometry: trail_runtime::ScreenGeometry,
    ) -> trail_base::TrailResult<Box<dyn trail_runtime::PlatformVisualObservationSubscription>> {
        Err(trail_base::TrailError::new(
            trail_base::TrailErrorCode::CapabilityUnavailable,
            "Fake hub has no visual observation.",
        ))
    }

    async fn shutdown(&self) -> trail_runtime::SessionTeardownReport {
        trail_runtime::SessionTeardownReport::clean()
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> trail_runtime::SessionTeardownReport {
        trail_runtime::SessionTeardownReport::clean()
    }
}

/// Answers each manifest path with fixed bytes and records what was asked.
pub(crate) struct StaticArtFetcher {
    files: std::collections::HashMap<String, Vec<u8>>,
    requested: Mutex<Vec<String>>,
}

impl StaticArtFetcher {
    pub(crate) fn new(files: std::collections::HashMap<String, Vec<u8>>) -> Self {
        Self { files, requested: Mutex::default() }
    }

    pub(crate) fn requested(&self) -> Vec<String> {
        locked(&self.requested).clone()
    }
}

#[async_trait::async_trait]
impl crate::AndroidDeviceArtFetching for StaticArtFetcher {
    async fn fetch(&self, url: &str) -> Result<Vec<u8>, crate::AndroidDeviceArtError> {
        locked(&self.requested).push(url.to_owned());
        let path = reqwest::Url::parse(url).map(|url| url.path().to_owned()).unwrap_or_default();
        let path = path
            .split("/device-art-resources/")
            .last()
            .and_then(|rest| rest.split_once('/').map(|(_, path)| path.to_owned()).or(Some(rest.to_owned())))
            .unwrap_or_default();
        self.files.get(&path).cloned().ok_or(crate::AndroidDeviceArtError::HttpStatus(404))
    }
}

/// A Runner that answers its geometry and counts the reads; nothing else of it is used.
pub(crate) struct FakeRunnerConnection {
    geometry: trail_runtime::ScreenGeometry,
    geometry_reads: std::sync::atomic::AtomicUsize,
}

impl FakeRunnerConnection {
    pub(crate) fn new(geometry: trail_runtime::ScreenGeometry) -> Self {
        Self { geometry, geometry_reads: std::sync::atomic::AtomicUsize::new(0) }
    }

    pub(crate) fn geometry_reads(&self) -> usize {
        self.geometry_reads.load(std::sync::atomic::Ordering::SeqCst)
    }

    fn unused() -> trail_base::TrailError {
        trail_base::TrailError::new(trail_base::TrailErrorCode::Internal, "Not used by these tests.")
    }
}

impl trail_base::Capabilities for FakeRunnerConnection {}

#[async_trait::async_trait]
impl trail_runtime::DeviceSessionConnection for FakeRunnerConnection {
    async fn ping(&self) -> trail_base::TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> trail_runtime::SessionTeardownReport {
        trail_runtime::SessionTeardownReport::clean()
    }
}

#[async_trait::async_trait]
impl trail_android_runner::AndroidRunnerRecoverableConnection for FakeRunnerConnection {
    async fn recover_absence(&self) -> trail_runtime::SessionTeardownReport {
        trail_runtime::SessionTeardownReport::clean()
    }
}

#[async_trait::async_trait]
impl trail_android_runner::AndroidRunnerOutputConnection for FakeRunnerConnection {
    async fn screen_geometry(&self) -> trail_base::TrailResult<trail_runtime::ScreenGeometry> {
        self.geometry_reads.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(self.geometry)
    }

    async fn capture_perception(
        &self,
        _request: trail_runtime::PerceptionRequest,
    ) -> trail_base::TrailResult<trail_runtime::PlatformPerceptionObservation> {
        Err(Self::unused())
    }
}

#[async_trait::async_trait]
impl trail_runtime::InputConnection for FakeRunnerConnection {
    async fn perform_input(
        &self,
        _request: trail_runtime::PlatformInputActionRequest,
    ) -> Result<trail_runtime::PlatformActionResult, trail_base::TrailError> {
        Err(Self::unused())
    }
}

impl trail_android_runner::AndroidRunnerSessionCapabilityConnection for FakeRunnerConnection {}

/// The cleanup of a Session generation on `emulator-5554`, over `runner`.
pub(crate) fn session_cleanup(
    device_id: &trail_base::DeviceId,
    runner: trail_android::command::SharedCommandRunner,
) -> std::sync::Arc<trail_android_runner::AndroidRunnerSessionCleanup> {
    use std::sync::Arc;
    let token = trail_runtime::GenerationToken {
        daemon_boot_id: "daemon-device-frame".into(),
        device_id: device_id.clone(),
        boot_identity: "12345678-1234-4234-8234-123456789abc".into(),
        ordinal: 1,
        session_id: "session-device-frame".into(),
    };
    let supervisor = trail_android_runner::AndroidRunnerProcessSupervisor::new(
        Arc::new(trail_android_runner::AndroidSubprocessRunnerProcessExecutor::new(runner.clone())),
        runner,
        Arc::new(trail_base::testing::FakeRuntimeClock::new(0)),
    );
    Arc::new(trail_android_runner::AndroidRunnerSessionCleanup::new(
        "adb",
        "emulator-5554",
        token,
        Arc::new(supervisor),
        Arc::new(trail_android_runner::AndroidRunnerGenerationState::new("Android Emulator")),
        Duration::from_secs(1),
    ))
}
