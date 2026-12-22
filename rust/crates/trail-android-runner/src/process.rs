//! The host process of one instrumentation: `adb shell am instrument -w`, which lives as long as
//! the Runner does.

use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use tokio::sync::{oneshot, watch};
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, SharedCommandRunner,
};
use trail_base::{TrailError, TrailErrorCode};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_runtime::GenerationToken;
use trail_stream::SpawnLedger;
use uuid::Uuid;

use crate::protocol::{AndroidRunnerHandshakeExpectation, AndroidRunnerPrivateProtocol};
use trail_android::AndroidDeviceUser;
use trail_android::{AndroidShellCommand, AndroidShellWord};

#[derive(Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidRunnerLaunchRequest {
    pub adb_path: PathBuf,
    pub serial: String,
    pub guest_port: u16,
    pub secret_base64: String,
    pub nonce: String,
    pub generation_token: GenerationToken,
    pub artifact_generation: String,
    pub build_identity: String,
    pub output_limit_bytes: usize,
    /// The Android user the instrumentation runs in (`am instrument --user N`).
    pub user: AndroidDeviceUser,
}

/// Never prints the generation's secret.
impl fmt::Debug for AndroidRunnerLaunchRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AndroidRunnerLaunchRequest")
            .field("guest_port", &self.guest_port)
            .field("artifact_generation", &self.artifact_generation)
            .field("build_identity", &self.build_identity)
            .field("user", &self.user)
            .finish_non_exhaustive()
    }
}

/// What a launch request is made from.
pub struct AndroidRunnerLaunchRequestInit {
    pub adb_path: PathBuf,
    pub serial: String,
    pub guest_port: u16,
    pub secret_base64: String,
    pub nonce: String,
    pub generation_token: GenerationToken,
    pub artifact_generation: String,
    pub build_identity: String,
    pub user: AndroidDeviceUser,
}

impl AndroidRunnerLaunchRequest {
    pub const RUNNER_APPLICATION_ID: &'static str = "app.vivaz.trail.runner";
    pub const RUNNER_COMPONENT: &'static str = "app.vivaz.trail.runner/.TrailRunnerInstrumentation";
    pub const DEFAULT_OUTPUT_LIMIT_BYTES: usize = 1024 * 1024;

    pub fn new(init: AndroidRunnerLaunchRequestInit) -> Result<Self, AndroidRunnerProcessError> {
        Self::with_output_limit(init, Self::DEFAULT_OUTPUT_LIMIT_BYTES)
    }

    pub fn with_output_limit(
        init: AndroidRunnerLaunchRequestInit,
        output_limit_bytes: usize,
    ) -> Result<Self, AndroidRunnerProcessError> {
        let invalid = || {
            AndroidRunnerProcessError::InvalidLaunch(SafeDiagnostic::new(
                "android_runner_launch_invalid",
                "Android Runner launch arguments are invalid.",
                Vec::new(),
            ))
        };
        let handshake = AndroidRunnerHandshakeExpectation::new(
            init.build_identity,
            init.artifact_generation,
            init.generation_token,
            init.nonce,
        )
        .map_err(|_| invalid())?;
        let secret_is_long_enough = STANDARD
            .decode(&init.secret_base64)
            .is_ok_and(|secret| secret.len() >= AndroidRunnerPrivateProtocol::MINIMUM_SECRET_BYTES);
        if init.adb_path.as_os_str().is_empty()
            || init.serial.is_empty()
            || init.guest_port == 0
            || output_limit_bytes == 0
            || !secret_is_long_enough
        {
            return Err(invalid());
        }
        Ok(Self {
            adb_path: init.adb_path,
            serial: init.serial,
            guest_port: init.guest_port,
            secret_base64: init.secret_base64,
            nonce: handshake.nonce,
            generation_token: handshake.generation_token,
            artifact_generation: handshake.artifact_generation,
            build_identity: handshake.build_identity,
            output_limit_bytes,
            user: init.user,
        })
    }

    pub fn command(&self) -> AndroidCommand {
        // Every `-e` value reaches the device `sh` through adb, so each goes through the one shell
        // quoting; `deviceID` carries the adb serial, which is device-supplied text.
        fn extra(words: &mut Vec<AndroidShellWord>, key: &'static str, value: impl Into<String>) {
            words.extend([AndroidShellWord::from("-e"), key.into(), AndroidShellWord::value(value)]);
        }
        let token = &self.generation_token;
        let mut words: Vec<AndroidShellWord> = vec!["am".into(), "instrument".into()];
        words.extend(self.user.words());
        words.push("-w".into());
        extra(&mut words, "port", self.guest_port.to_string());
        extra(&mut words, "secret", self.secret_base64.as_str());
        extra(&mut words, "nonce", self.nonce.as_str());
        extra(&mut words, "deviceID", token.device_id.as_str());
        extra(&mut words, "bootIdentity", token.boot_identity.as_str());
        extra(&mut words, "daemonBootID", token.daemon_boot_id.as_str());
        extra(&mut words, "sessionID", token.session_id.as_str());
        extra(&mut words, "generationOrdinal", token.ordinal.to_string());
        extra(&mut words, "artifactGeneration", self.artifact_generation.as_str());
        extra(&mut words, "buildIdentity", self.build_identity.as_str());
        words.push(Self::RUNNER_COMPONENT.into());

        let mut arguments = vec!["-s".to_owned(), self.serial.clone()];
        arguments.extend(AndroidShellCommand::new(words).adb_arguments());
        let mut command = AndroidCommand::new(self.adb_path.clone(), arguments);
        command.output_limit_bytes = self.output_limit_bytes;
        command
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidRunnerProcessError {
    InvalidLaunch(SafeDiagnostic),
    ConflictingLaunch(SafeDiagnostic),
    CommandFailed(SafeDiagnostic),
    AbsenceUnproven(SafeDiagnostic),
}

impl AndroidRunnerProcessError {
    pub fn diagnostic(&self) -> &SafeDiagnostic {
        match self {
            Self::InvalidLaunch(diagnostic)
            | Self::ConflictingLaunch(diagnostic)
            | Self::CommandFailed(diagnostic)
            | Self::AbsenceUnproven(diagnostic) => diagnostic,
        }
    }

    pub fn trail_error(&self) -> TrailError {
        let (code, retryable) = match self {
            Self::InvalidLaunch(_) => (TrailErrorCode::InvalidArgument, false),
            _ => (TrailErrorCode::RunnerUnavailable, true),
        };
        let diagnostic = self.diagnostic();
        diagnostic
            .fields
            .iter()
            .fold(TrailError::new(code, diagnostic.message.clone()).retryable(retryable), |error, field| {
                error.detail(field.key.clone(), field.value.clone())
            })
    }
}

impl fmt::Display for AndroidRunnerProcessError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.diagnostic().message)
    }
}

impl std::error::Error for AndroidRunnerProcessError {}

pub type AndroidRunnerProcessResult = Result<CommandResult, AndroidRunnerProcessError>;

pub trait AndroidRunnerProcessExecuting: Send + Sync {
    fn start(&self, command: AndroidCommand) -> Arc<dyn AndroidRunnerRunningProcess>;
}

#[async_trait]
pub trait AndroidRunnerRunningProcess: Send + Sync {
    fn identity(&self) -> Uuid;

    /// How the process ended. Dropping the future stops the wait, not the process.
    async fn wait(&self) -> AndroidRunnerProcessResult;

    async fn wait_until_terminal(&self);

    /// Stops the process and waits for it to be gone; `None` when it did not end with a result.
    async fn terminate(&self) -> Option<CommandResult>;
}

/// Runs the instrumentation through the command runner, with no deadline: stopping it drops the
/// run, which kills the child.
pub struct AndroidSubprocessRunnerProcessExecutor {
    runner: SharedCommandRunner,
}

impl AndroidSubprocessRunnerProcessExecutor {
    pub fn new(runner: SharedCommandRunner) -> Self {
        Self { runner }
    }
}

impl AndroidRunnerProcessExecuting for AndroidSubprocessRunnerProcessExecutor {
    fn start(&self, command: AndroidCommand) -> Arc<dyn AndroidRunnerRunningProcess> {
        let (cancel, cancel_requested) = oneshot::channel::<()>();
        let (sender, result) = watch::channel(None);
        let runner = self.runner.clone();
        SpawnLedger::shared().record_start(&path_text(&command.executable), &command.arguments);
        tokio::spawn(async move {
            let cancelled = async {
                if cancel_requested.await.is_err() {
                    // Nobody can stop it anymore; it ends on its own.
                    std::future::pending::<()>().await;
                }
            };
            let outcome = tokio::select! {
                biased;
                () = cancelled => Err(AndroidRunnerProcessError::CommandFailed(SafeDiagnostic::new(
                    "android_runner_process_cancelled",
                    "The Android Runner host process was cancelled.",
                    Vec::new(),
                ))),
                result = runner.run(command, Duration::MAX) => result.map_err(process_failure),
            };
            sender.send_replace(Some(outcome));
        });
        Arc::new(SubprocessRunningProcess { identity: Uuid::new_v4(), cancel: Mutex::new(Some(cancel)), result })
    }
}

fn path_text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn process_failure(error: CommandError) -> AndroidRunnerProcessError {
    let diagnostic = |code: &str, message: &str, fields| SafeDiagnostic::new(code, message, fields);
    match error.kind {
        CommandErrorKind::InvalidOutputLimit => AndroidRunnerProcessError::InvalidLaunch(diagnostic(
            "android_runner_output_limit_invalid",
            "The Android Runner process output limit must be positive.",
            Vec::new(),
        )),
        CommandErrorKind::InvalidEnvironmentKey => AndroidRunnerProcessError::InvalidLaunch(diagnostic(
            "android_runner_environment_invalid",
            "An Android Runner process environment key is invalid.",
            vec![DiagnosticField::new("environmentKey", error.cause.clone().unwrap_or_default())],
        )),
        CommandErrorKind::TimedOut | CommandErrorKind::SubprocessFailed => {
            AndroidRunnerProcessError::CommandFailed(diagnostic(
                "android_runner_process_failed",
                "The Android Runner host process could not be executed.",
                vec![DiagnosticField::new("causeType", error.code())],
            ))
        }
    }
}

struct SubprocessRunningProcess {
    identity: Uuid,
    cancel: Mutex<Option<oneshot::Sender<()>>>,
    result: watch::Receiver<Option<AndroidRunnerProcessResult>>,
}

#[async_trait]
impl AndroidRunnerRunningProcess for SubprocessRunningProcess {
    fn identity(&self) -> Uuid {
        self.identity
    }

    async fn wait(&self) -> AndroidRunnerProcessResult {
        let mut result = self.result.clone();
        let ended = result.wait_for(Option::is_some).await.ok().and_then(|value| value.clone());
        // Only a task that panicked, or a runtime going down, ends without a result.
        ended.unwrap_or_else(|| {
            Err(AndroidRunnerProcessError::CommandFailed(SafeDiagnostic::new(
                "android_runner_process_failed",
                "The Android Runner host process could not be executed.",
                Vec::new(),
            )))
        })
    }

    async fn wait_until_terminal(&self) {
        // The result is read by `wait`; this only waits for there to be one.
        let _ = self.wait().await;
    }

    async fn terminate(&self) -> Option<CommandResult> {
        let cancel = self.cancel.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(cancel) = cancel {
            // A process that already ended has nobody to tell.
            let _ = cancel.send(());
        }
        self.wait().await.ok()
    }
}
