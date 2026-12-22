//! Owns the remote jar and the long-running scrcpy process as one transaction.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use trail_android::command::{AndroidCommand, CommandError, CommandResult, SharedCommandRunner, CommandRunner};
use trail_android::log::STREAM;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use super::android_scrcpy_protocol::AndroidScrcpyProtocol;
use super::android_stream_process::{AndroidStreamProcessExecuting, AndroidStreamRunningProcess};

const COMMAND_TIMEOUT: Duration = Duration::from_secs(10);

/// What the scrcpy server of a launch is for. Each launch has its own `scid`, so its jar, socket
/// and guest process never collide with another server on the same device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyRole {
    /// The mirror: H.264 video plus the control channel.
    Mirror,
    /// Recording sound: raw PCM of the device's playback, no video and no control.
    AudioCapture,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidScrcpyLaunchConfiguration {
    pub adb_path: PathBuf,
    pub serial: String,
    pub server_artifact_path: PathBuf,
    pub session_id: u32,
    pub maximum_size: i64,
    pub maximum_frames_per_second: i64,
    pub video_bit_rate: i64,
    pub role: AndroidScrcpyRole,
}

impl AndroidScrcpyLaunchConfiguration {
    /// The mirror's longer side, in pixels. scrcpy's `max_size` caps the longer side, so a
    /// 1080×2400 phone streams at 720×1600: sharp on a Retina window, inside the guest encoder's
    /// 2048 cap (the only encoder the emulator offers is software AVC), measured ~+14 ms per frame
    /// over 1080.
    pub const DEFAULT_MAXIMUM_SIZE: i64 = 1_600;
    pub const DEFAULT_MAXIMUM_FRAMES_PER_SECOND: i64 = 60;
    pub const DEFAULT_VIDEO_BIT_RATE: i64 = 8_000_000;

    #[allow(clippy::too_many_arguments, reason = "one launch is exactly these values")]
    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        server_artifact_path: impl Into<PathBuf>,
        session_id: u32,
        maximum_size: i64,
        maximum_frames_per_second: i64,
        video_bit_rate: i64,
        role: AndroidScrcpyRole,
    ) -> TrailResult<Self> {
        let adb_path = adb_path.into();
        let serial = serial.into();
        let server_artifact_path = server_artifact_path.into();
        if adb_path.as_os_str().is_empty()
            || serial.is_empty()
            || server_artifact_path.as_os_str().is_empty()
            || session_id > 0x7FFF_FFFF
            || maximum_size < 0
            || maximum_frames_per_second <= 0
            || video_bit_rate <= 0
        {
            return Err(AndroidScrcpyProcessError::InvalidLaunch.into());
        }
        Ok(Self {
            adb_path,
            serial,
            server_artifact_path,
            session_id,
            maximum_size,
            maximum_frames_per_second,
            video_bit_rate,
            role,
        })
    }

    pub fn mirror(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        server_artifact_path: impl Into<PathBuf>,
        session_id: u32,
    ) -> TrailResult<Self> {
        Self::new(
            adb_path,
            serial,
            server_artifact_path,
            session_id,
            Self::DEFAULT_MAXIMUM_SIZE,
            Self::DEFAULT_MAXIMUM_FRAMES_PER_SECOND,
            Self::DEFAULT_VIDEO_BIT_RATE,
            AndroidScrcpyRole::Mirror,
        )
    }

    /// The same launch over another adb route of the device (same scid, so the same guest
    /// resources).
    pub fn replacing_serial(&self, serial: impl Into<String>) -> TrailResult<Self> {
        Self::new(
            self.adb_path.clone(),
            serial,
            self.server_artifact_path.clone(),
            self.session_id,
            self.maximum_size,
            self.maximum_frames_per_second,
            self.video_bit_rate,
            self.role,
        )
    }

    pub fn session_id_hex(&self) -> String {
        format!("{:08x}", self.session_id)
    }

    pub fn socket_name(&self) -> String {
        format!("scrcpy_{}", self.session_id_hex())
    }

    pub fn remote_artifact_path(&self) -> String {
        format!("/data/local/tmp/trail-scrcpy-{}.jar", self.session_id_hex())
    }

    fn command(&self, arguments: impl IntoIterator<Item = String>) -> AndroidCommand {
        let serial = [String::from("-s"), self.serial.clone()];
        AndroidCommand::new(self.adb_path.clone(), serial.into_iter().chain(arguments))
    }

    fn shell(&self, arguments: &[&str]) -> AndroidCommand {
        self.command(std::iter::once("shell").chain(arguments.iter().copied()).map(str::to_owned))
    }

    pub fn push_command(&self) -> AndroidCommand {
        self.command([
            "push".to_owned(),
            self.server_artifact_path.to_string_lossy().into_owned(),
            self.remote_artifact_path(),
        ])
    }

    pub fn server_command(&self) -> AndroidCommand {
        let classpath = format!("CLASSPATH={}", self.remote_artifact_path());
        let scid = format!("scid={}", self.session_id_hex());
        let mut arguments = vec![
            classpath.as_str(),
            "app_process",
            "/",
            "com.genymobile.scrcpy.Server",
            AndroidScrcpyProtocol::SERVER_VERSION,
            scid.as_str(),
            // The server listens on `localabstract:<socket name>` and Trail opens it through the
            // adb server's socket: no port on the host that another process could take.
            "tunnel_forward=true",
        ];
        let max_size = format!("max_size={}", self.maximum_size);
        let max_fps = format!("max_fps={}", self.maximum_frames_per_second);
        let bit_rate = format!("video_bit_rate={}", self.video_bit_rate);
        match self.role {
            AndroidScrcpyRole::Mirror => arguments.extend([
                "audio=false",
                "control=true",
                "cleanup=true",
                "video_codec=h264",
                max_size.as_str(),
                max_fps.as_str(),
                bit_rate.as_str(),
                "log_level=info",
            ]),
            // Sound only: raw PCM of what the device plays. `audio_dup` (Android 13+) keeps the
            // sound playing on the device while it is captured; the caller never launches this
            // below API 33.
            AndroidScrcpyRole::AudioCapture => arguments.extend([
                "video=false",
                "control=false",
                "audio=true",
                "audio_codec=raw",
                "audio_source=playback",
                "audio_dup=true",
                "cleanup=true",
                "log_level=info",
            ]),
        }
        let mut command = self.shell(&arguments);
        command.output_limit_bytes = 1_024 * 1_024;
        command
    }

    pub fn remove_artifact_command(&self) -> AndroidCommand {
        self.shell(&["rm", "-f", &self.remote_artifact_path()])
    }

    pub fn guest_process_probe_command(&self) -> AndroidCommand {
        let mut command = self.shell(&["ps", "-A", "-o", "PID,ARGS"]);
        command.output_limit_bytes = 2 * 1_024 * 1_024;
        command
    }

    pub fn guest_process_kill_command(&self, pid: i32) -> AndroidCommand {
        self.shell(&["kill", "-2", &pid.to_string()])
    }

    pub fn remote_artifact_absence_probe_command(&self) -> AndroidCommand {
        self.shell(&["test", "!", "-e", &self.remote_artifact_path()])
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyCleanupIssue {
    pub operation: String,
    pub cause: String,
}

impl AndroidScrcpyCleanupIssue {
    pub fn new(operation: impl Into<String>, cause: impl Into<String>) -> Self {
        Self { operation: operation.into(), cause: cause.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyCleanupReport {
    pub process_terminated: bool,
    pub guest_process_absent: bool,
    pub remote_artifact_absent: bool,
    pub issues: Vec<AndroidScrcpyCleanupIssue>,
}

impl AndroidScrcpyCleanupReport {
    pub fn resource_absence_proven(&self) -> bool {
        self.guest_process_absent && self.remote_artifact_absent
    }

    pub fn is_clean(&self) -> bool {
        self.resource_absence_proven() && self.issues.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidScrcpyProcessError {
    InvalidLaunch,
    CommandFailed { operation: String, standard_error: String },
    StartRolledBack { operation: String, cleanup_issues: Vec<AndroidScrcpyCleanupIssue> },
}

impl std::fmt::Display for AndroidScrcpyProcessError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for AndroidScrcpyProcessError {}

impl From<AndroidScrcpyProcessError> for TrailError {
    fn from(error: AndroidScrcpyProcessError) -> Self {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, error.to_string()).retryable(true)
    }
}

type Report = Shared<BoxFuture<'static, AndroidScrcpyCleanupReport>>;

enum LeaseState {
    Running(Arc<Box<dyn AndroidStreamRunningProcess>>),
    Stopping(Report),
    Stopped(AndroidScrcpyCleanupReport),
    Recovering { previous: AndroidScrcpyCleanupReport, task: Report },
}

/// A failed start rolls back every acquired resource; stop is concurrent-safe and idempotent.
pub struct AndroidScrcpyProcessLease {
    configuration: AndroidScrcpyLaunchConfiguration,
    commands: SharedCommandRunner,
    clock: SharedClock,
    state: Mutex<LeaseState>,
}

impl AndroidScrcpyProcessLease {
    pub async fn start(
        configuration: AndroidScrcpyLaunchConfiguration,
        commands: SharedCommandRunner,
        processes: &dyn AndroidStreamProcessExecuting,
        clock: SharedClock,
    ) -> Result<Self, AndroidScrcpyProcessError> {
        match require_success(configuration.push_command(), "push", &commands).await {
            Ok(()) => {
                let process = processes.start(configuration.server_command());
                Ok(Self {
                    configuration,
                    commands,
                    clock,
                    state: Mutex::new(LeaseState::Running(Arc::new(process))),
                })
            }
            // Nothing was pushed, so there is nothing to remove.
            Err(error) => Err(AndroidScrcpyProcessError::StartRolledBack {
                operation: error.to_string(),
                cleanup_issues: Vec::new(),
            }),
        }
    }

    pub fn configuration(&self) -> &AndroidScrcpyLaunchConfiguration {
        &self.configuration
    }

    fn lock(&self) -> MutexGuard<'_, LeaseState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// How the server ended; `Cancelled` once a stop began.
    pub async fn wait_for_exit(&self) -> TrailResult<Result<CommandResult, CommandError>> {
        let process = match &*self.lock() {
            LeaseState::Running(process) => Some(process.clone()),
            _ => None,
        };
        match process {
            Some(process) => Ok(process.wait().await),
            None => Err(TrailError::new(TrailErrorCode::Cancelled, "The scrcpy process was stopped.")),
        }
    }

    pub async fn stop(&self) -> AndroidScrcpyCleanupReport {
        let task = {
            let mut state = self.lock();
            match &*state {
                LeaseState::Stopped(report) => return report.clone(),
                LeaseState::Recovering { previous, .. } => return previous.clone(),
                LeaseState::Stopping(task) => task.clone(),
                LeaseState::Running(process) => {
                    let task = shared_report(tokio::spawn(stop_running(
                        process.clone(),
                        self.configuration.clone(),
                        self.commands.clone(),
                        self.clock.clone(),
                    )));
                    *state = LeaseState::Stopping(task.clone());
                    task
                }
            }
        };
        let report = task.await;
        let mut state = self.lock();
        if matches!(*state, LeaseState::Stopping(_)) {
            *state = LeaseState::Stopped(report.clone());
        }
        report
    }

    /// Re-audits and recovers only resources owned by this scrcpy `scid`. An inconclusive result
    /// remains retryable; a fully proven result is cached and reused without touching ADB again.
    /// `guest_serial` runs the guest proofs and artifact removal over another route of the same
    /// device when the launch serial is gone (the cable was pulled, the same boot is on Wi-Fi).
    pub async fn recover_absence(&self, guest_serial: Option<String>) -> AndroidScrcpyCleanupReport {
        enum Step {
            Stop,
            Done(AndroidScrcpyCleanupReport),
            Await(Report),
        }
        loop {
            let step = {
                let mut state = self.lock();
                match &*state {
                    LeaseState::Running(_) | LeaseState::Stopping(_) => Step::Stop,
                    LeaseState::Recovering { task, .. } => Step::Await(task.clone()),
                    LeaseState::Stopped(report) if report.resource_absence_proven() => Step::Done(report.clone()),
                    LeaseState::Stopped(report) => {
                        let previous = report.clone();
                        let task = shared_report(tokio::spawn(recover_owned_resources(
                            previous.clone(),
                            self.recovery_configuration(guest_serial.as_deref()),
                            self.commands.clone(),
                            self.clock.clone(),
                        )));
                        *state = LeaseState::Recovering { previous, task: task.clone() };
                        Step::Await(task)
                    }
                }
            };
            match step {
                Step::Stop => {
                    self.stop().await;
                }
                Step::Done(report) => return report,
                Step::Await(task) => {
                    let report = task.await;
                    let mut state = self.lock();
                    if matches!(*state, LeaseState::Recovering { .. }) {
                        *state = LeaseState::Stopped(report.clone());
                    }
                    return report;
                }
            }
        }
    }

    fn recovery_configuration(&self, guest_serial: Option<&str>) -> AndroidScrcpyLaunchConfiguration {
        let Some(serial) = guest_serial.filter(|serial| *serial != self.configuration.serial) else {
            return self.configuration.clone();
        };
        self.configuration.replacing_serial(serial).unwrap_or_else(|error| {
            STREAM.debug(
                "scrcpy recovery kept the launch serial: override rejected",
                &[("cause", LogValue::private(error))],
            );
            self.configuration.clone()
        })
    }
}

fn shared_report(task: tokio::task::JoinHandle<AndroidScrcpyCleanupReport>) -> Report {
    task.map(|result| {
        result.unwrap_or_else(|error| AndroidScrcpyCleanupReport {
            process_terminated: false,
            guest_process_absent: false,
            remote_artifact_absent: false,
            issues: vec![AndroidScrcpyCleanupIssue::new("teardown_task", error.to_string())],
        })
    })
    .boxed()
    .shared()
}

async fn stop_running(
    process: Arc<Box<dyn AndroidStreamRunningProcess>>,
    configuration: AndroidScrcpyLaunchConfiguration,
    commands: SharedCommandRunner,
    clock: SharedClock,
) -> AndroidScrcpyCleanupReport {
    let terminated = process.terminate().await.is_some();
    let (guest_absent, mut issues) = stop_guest_and_prove_absence(&configuration, &commands, &clock).await;
    let mut resource_issues = Vec::new();
    cleanup(configuration.remove_artifact_command(), "remove_artifact", &commands, &mut resource_issues).await;
    let remote_artifact_absent = !resource_issues.iter().any(|issue| issue.operation == "remove_artifact");
    issues.append(&mut resource_issues);
    AndroidScrcpyCleanupReport {
        process_terminated: terminated,
        guest_process_absent: guest_absent,
        remote_artifact_absent,
        issues,
    }
}

async fn run(commands: &SharedCommandRunner, command: AndroidCommand) -> Result<CommandResult, CommandError> {
    CommandRunner::run(commands, command, COMMAND_TIMEOUT).await
}

async fn require_success(
    command: AndroidCommand,
    operation: &str,
    commands: &SharedCommandRunner,
) -> Result<(), AndroidScrcpyProcessError> {
    let failed = |standard_error: String| AndroidScrcpyProcessError::CommandFailed {
        operation: operation.to_owned(),
        standard_error,
    };
    let result = run(commands, command).await.map_err(|error| failed(error.to_string()))?;
    if result.termination.succeeded() { Ok(()) } else { Err(failed(result.standard_error)) }
}

async fn cleanup(
    command: AndroidCommand,
    operation: &str,
    commands: &SharedCommandRunner,
    issues: &mut Vec<AndroidScrcpyCleanupIssue>,
) {
    match run(commands, command).await {
        Ok(result) if result.termination.succeeded() => {}
        Ok(result) => issues.push(AndroidScrcpyCleanupIssue::new(operation, result.standard_error)),
        Err(error) => issues.push(AndroidScrcpyCleanupIssue::new(operation, error.to_string())),
    }
}

async fn stop_guest_and_prove_absence(
    configuration: &AndroidScrcpyLaunchConfiguration,
    commands: &SharedCommandRunner,
    clock: &SharedClock,
) -> (bool, Vec<AndroidScrcpyCleanupIssue>) {
    let mut issues = Vec::new();
    let initial = match guest_process_ids(configuration, commands).await {
        Ok(pids) => pids,
        Err(issue) => {
            issues.push(issue);
            return (false, issues);
        }
    };
    if initial.is_empty() {
        return (true, issues);
    }
    for pid in initial {
        cleanup(configuration.guest_process_kill_command(pid), &format!("kill_guest_{pid}"), commands, &mut issues)
            .await;
    }
    clock.sleep_for(Duration::from_millis(50)).await;
    match guest_process_ids(configuration, commands).await {
        Ok(pids) if pids.is_empty() => (true, issues),
        Ok(_) => {
            issues.push(AndroidScrcpyCleanupIssue::new(
                "prove_guest_absence",
                "The scoped scrcpy guest process remained live after teardown.",
            ));
            (false, issues)
        }
        Err(issue) => {
            issues.push(issue);
            (false, issues)
        }
    }
}

async fn guest_process_ids(
    configuration: &AndroidScrcpyLaunchConfiguration,
    commands: &SharedCommandRunner,
) -> Result<Vec<i32>, AndroidScrcpyCleanupIssue> {
    let result = run(commands, configuration.guest_process_probe_command())
        .await
        .map_err(|error| AndroidScrcpyCleanupIssue::new("probe_guest", error.to_string()))?;
    if !result.termination.succeeded() {
        return Err(AndroidScrcpyCleanupIssue::new("probe_guest", result.standard_error));
    }
    let session_argument = format!("scid={}", configuration.session_id_hex());
    let pids: BTreeSet<i32> = result
        .standard_output
        .lines()
        .filter_map(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            let owned = fields.contains(&"com.genymobile.scrcpy.Server") && fields.contains(&session_argument.as_str());
            owned.then(|| fields.first()?.parse().ok()).flatten()
        })
        .collect();
    Ok(pids.into_iter().collect())
}

async fn recover_owned_resources(
    previous: AndroidScrcpyCleanupReport,
    configuration: AndroidScrcpyLaunchConfiguration,
    commands: SharedCommandRunner,
    clock: SharedClock,
) -> AndroidScrcpyCleanupReport {
    let (guest_absent, mut issues) = stop_guest_and_prove_absence(&configuration, &commands, &clock).await;

    let mut inconclusive = Vec::new();
    cleanup(configuration.remove_artifact_command(), "remove_artifact", &commands, &mut inconclusive).await;
    if !inconclusive.is_empty() {
        STREAM.debug(
            "scrcpy recovery command was inconclusive",
            &[("operation", LogValue::private("remove_artifact"))],
        );
    }

    let mut artifact = Vec::new();
    cleanup(configuration.remote_artifact_absence_probe_command(), "probe_artifact", &commands, &mut artifact).await;
    let artifact_absent = artifact.is_empty();
    issues.append(&mut artifact);
    AndroidScrcpyCleanupReport {
        process_terminated: previous.process_terminated,
        guest_process_absent: guest_absent,
        remote_artifact_absent: artifact_absent,
        issues,
    }
}
