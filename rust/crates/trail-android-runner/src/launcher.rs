//! Installs, starts and authenticates one generation's Runner, the same way on every Android
//! device: the emulator and a physical device differ only in how the launch target is confirmed
//! right before the Runner starts.

use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use trail_android::command::{AndroidCommand, CommandRunner, CommandTermination, SharedCommandRunner};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{GenerationToken, SessionSetupFailure};
use trail_session::RuntimePolicy;

use crate::artifact::AndroidRunnerArtifactInputs;
use crate::artifact_materializer::AndroidRunnerArtifactMaterializing;
use crate::connection::{AndroidRunnerSessionCapabilityConnection, LOG};
use crate::installer::{AndroidRunnerInstallTarget, AndroidRunnerInstallerError, AndroidRunnerInstalling};
use crate::launch_error::AndroidRunnerLaunchError;
use crate::process::{AndroidRunnerLaunchRequest, AndroidRunnerLaunchRequestInit, AndroidRunnerRunningProcess};
use crate::process_supervisor::{
    AndroidRunnerExitReason, AndroidRunnerInstrumentationOutcome, AndroidRunnerProcessSupervisor,
};
use crate::protocol::{AndroidRunnerHandshakeExpectation, AndroidRunnerPrivateProtocol};
use crate::session_cleanup::AndroidRunnerSessionCleanup;
use crate::session_opener::{AndroidRunnerSessionOpenRequest, AndroidRunnerSessionOpening};
use trail_android::AndroidDeviceUser;

static DEVICE_LOG: Logger = Logger::new(Area::Android, "device");

/// What starting a Runner for one generation needs, at Session setup or after an unlock.
#[derive(Clone)]
pub struct AndroidRunnerLaunchContext {
    pub device_id: DeviceId,
    pub token: GenerationToken,
    /// The boot the Runner starts on: the token's, or the new one after a restart inside the
    /// Session (the Runner still carries the token's identity in its handshake).
    pub boot_identity: String,
    pub policy: RuntimePolicy,
    pub adb_path: PathBuf,
    pub initial_serial: String,
    pub cleanup: Arc<AndroidRunnerSessionCleanup>,
    /// See `AndroidRunnerInstallTarget::launch_identity`.
    pub launch_identity: Option<String>,
}

/// Re-resolves the device just before the Runner starts and returns the adb serial to start it on;
/// fails when the device changed under the setup (another boot, another transport).
pub type AndroidRunnerTargetConfirmation =
    Arc<dyn Fn(AndroidRunnerLaunchContext) -> Pin<Box<dyn Future<Output = TrailResult<String>> + Send>> + Send + Sync>;

pub struct AndroidRunnerLauncherParts {
    pub artifact_materializer: Arc<dyn AndroidRunnerArtifactMaterializing>,
    pub artifact_inputs: AndroidRunnerArtifactInputs,
    pub installer: Arc<dyn AndroidRunnerInstalling>,
    pub process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    pub session_opener: Arc<dyn AndroidRunnerSessionOpening>,
    pub command_runner: SharedCommandRunner,
    pub guest_port: u16,
    pub confirm_target: AndroidRunnerTargetConfirmation,
}

pub struct AndroidRunnerLauncher {
    parts: AndroidRunnerLauncherParts,
}

/// Closed public cause for retrying setup after forgetting the cached Runner install.
#[derive(Debug, Clone, Copy)]
enum ReinstallRetryReason {
    BuildMismatch,
    InstrumentationMissing,
    ProcessCrashed,
    RunnerIncompatible,
    RunnerExitedBeforeReady,
}

impl ReinstallRetryReason {
    const fn as_str(self) -> &'static str {
        match self {
            Self::BuildMismatch => "build_mismatch",
            Self::InstrumentationMissing => "instrumentation_missing",
            Self::ProcessCrashed => "process_crashed",
            Self::RunnerIncompatible => "runner_incompatible",
            Self::RunnerExitedBeforeReady => "runner_exited_before_ready",
        }
    }

    /// A Runner that exited before its channel opened (absent, replaced or crashing) or that
    /// answered with another build's identity. Anything else (a deadline, an authentication
    /// failure, a transport error) is not fixed by installing again.
    fn of(error: &AndroidRunnerLaunchError) -> Option<Self> {
        let incompatible =
            |code: TrailErrorCode| (code == TrailErrorCode::RunnerIncompatible).then_some(Self::RunnerIncompatible);
        match error {
            AndroidRunnerLaunchError::ExitedBeforeReady { exit_reason, .. } => Some(match exit_reason {
                AndroidRunnerExitReason::BuildMismatch => Self::BuildMismatch,
                AndroidRunnerExitReason::InstrumentationMissing => Self::InstrumentationMissing,
                AndroidRunnerExitReason::ProcessCrashed => Self::ProcessCrashed,
                _ => Self::RunnerExitedBeforeReady,
            }),
            AndroidRunnerLaunchError::Setup(failure) => incompatible(failure.error.code),
            AndroidRunnerLaunchError::Trail(error) => incompatible(error.code),
            AndroidRunnerLaunchError::Protocol(error) => incompatible(error.trail_error().code),
            _ => None,
        }
    }
}

/// The `reason` detail of a definite Runner failure: clients word it (the apps say what to do).
const RUNNER_NOT_STARTING: &str = "runner_not_starting";
const RUNNER_STILL_INCOMPATIBLE: &str = "runner_still_incompatible";
const RUNNER_INSTALL_REFUSED: &str = "runner_install_refused";

fn still_incompatible_message() -> String {
    format!(
        "The Android Runner (Trail Helper) on this device is still another build after Trail installed it again. \
         Another Trail may be installing its own Runner on this device. Close it, or uninstall \
         {} from the device, then open it again.",
        AndroidRunnerLaunchRequest::RUNNER_APPLICATION_ID
    )
}

/// The error of the second try, with the cause's details and the way out. `details` of `underlying`
/// lose their `reason`: the definite failure names its own.
fn definite(underlying: &TrailError, code: TrailErrorCode, message: String, reason: &str) -> TrailError {
    underlying
        .details
        .iter()
        .filter(|detail| detail.key != "reason")
        .fold(TrailError::new(code, message), |error, detail| error.detail(detail.key.clone(), detail.value.clone()))
        .detail("reinstallAttempted", "true")
        .detail("reason", reason)
        .detail("cause", underlying.message.clone())
}

/// Installing again already failed to fix it, so a definite cause (the Runner still does not start,
/// still has another identity, or the install was refused) is not retryable: the device usage
/// settles as failed with this message instead of repeating. A transient error keeps its shape.
fn reinstall_failure(error: AndroidRunnerLaunchError) -> AndroidRunnerLaunchError {
    use AndroidRunnerLaunchError as Launch;
    let application = AndroidRunnerLaunchRequest::RUNNER_APPLICATION_ID;
    match &error {
        Launch::ExitedBeforeReady { exit_reason: AndroidRunnerExitReason::BuildMismatch, error: underlying } => {
            Launch::Trail(definite(
                underlying,
                TrailErrorCode::RunnerIncompatible,
                still_incompatible_message(),
                RUNNER_STILL_INCOMPATIBLE,
            ))
        }
        Launch::ExitedBeforeReady { error: underlying, .. } => Launch::Trail(definite(
            underlying,
            underlying.code,
            format!(
                "The Android Runner (Trail Helper) did not start even after Trail installed it again. \
                 Another Trail or a person may be replacing or removing it on this device. \
                 Close the other Trail that uses this device, or uninstall \
                 {application} from the device, then open it again."
            ),
            RUNNER_NOT_STARTING,
        )),
        Launch::Setup(failure) if failure.error.code == TrailErrorCode::RunnerIncompatible => {
            Launch::Setup(SessionSetupFailure {
                error: definite(
                    &failure.error,
                    failure.error.code,
                    still_incompatible_message(),
                    RUNNER_STILL_INCOMPATIBLE,
                ),
                resource_absence_proven: failure.resource_absence_proven,
            })
        }
        Launch::Trail(underlying) if underlying.code == TrailErrorCode::RunnerIncompatible => Launch::Trail(definite(
            underlying,
            underlying.code,
            still_incompatible_message(),
            RUNNER_STILL_INCOMPATIBLE,
        )),
        Launch::Installer(installer)
            if matches!(
                installer,
                AndroidRunnerInstallerError::InstallFailed(_) | AndroidRunnerInstallerError::UninstallFailed(_)
            ) =>
        {
            let message = format!(
                "The Android Runner (Trail Helper) could not be installed again on this device. \
                 Check the device allows installs over USB or adb, free its storage, or uninstall \
                 {application} from the device, then open it again."
            );
            let mapped = installer
                .diagnostic()
                .fields
                .iter()
                .filter(|field| field.key != "reason")
                .fold(TrailError::new(TrailErrorCode::RunnerInstallFailed, message), |error, field| {
                    error.detail(field.key.clone(), field.value.clone())
                })
                .detail("reinstallAttempted", "true")
                .detail("reason", RUNNER_INSTALL_REFUSED);
            Launch::Trail(mapped)
        }
        _ => error,
    }
}

impl AndroidRunnerLauncher {
    pub fn new(parts: AndroidRunnerLauncherParts) -> Self {
        Self { parts }
    }

    /// Installs, starts and authenticates the generation's Runner and attaches it to the
    /// generation's cleanup. A Runner the cleanup no longer accepts is shut down here.
    ///
    /// The installer remembers a healthy install, so a Runner removed or replaced from outside
    /// (another Trail, an uninstall) is not noticed up front: the normal path stays free of probes.
    /// When the Runner does not start, or starts with another build's identity, the record is
    /// dropped and the whole setup runs once more, which probes, installs or updates and starts
    /// again. Exactly one retry: a second failure is reported with what to do. Each try keeps its
    /// own deadlines; the retry is reached only after a fast failure (the process exited, or the
    /// handshake named another build), never after a deadline ran out.
    pub async fn launch(
        &self,
        context: &AndroidRunnerLaunchContext,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        let _transition = context.cleanup.begin_launch()?;
        let error = match self.launch_once(context).await {
            Ok(connection) => return Ok(connection),
            Err(error) => error,
        };
        let Some(reason) = ReinstallRetryReason::of(&error) else { return Err(error) };
        LOG.warning(
            "android_runner_reinstall_retry",
            &[
                ("serial", LogValue::id(&context.initial_serial)),
                ("reason", LogValue::public(reason.as_str())),
                ("error", LogValue::private(&error)),
            ],
        );
        self.parts.installer.invalidate(&context.initial_serial).await;
        self.launch_once(context).await.map_err(reinstall_failure)
    }

    async fn launch_once(
        &self,
        context: &AndroidRunnerLaunchContext,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        let parts = &self.parts;
        let policy = context.policy;
        let artifact = parts.artifact_materializer.materialize(parts.artifact_inputs.clone()).await?;
        let target = AndroidRunnerInstallTarget::new(
            context.initial_serial.clone(),
            context.boot_identity.clone(),
            context.launch_identity.clone(),
        )?;
        parts
            .installer
            .ensure_installed(
                &artifact,
                &target,
                &context.adb_path,
                Duration::from_nanos(policy.installation_deadline_nanoseconds),
                false,
            )
            .await?;

        // A previous daemon may have left only the guest component alive. Trail owns this package,
        // so clear it and prove absence before publishing a new generation.
        let preflight = parts
            .process_supervisor
            .stop_and_prove_absence(
                &context.adb_path,
                &context.initial_serial,
                None,
                Duration::from_nanos(policy.resource_cleanup_deadline_nanoseconds),
            )
            .await?;
        if !preflight.resource_absence_proven() {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "A previous Android Runner generation could not be retired.",
            )
            .retryable(true)
            .into());
        }

        let serial = (parts.confirm_target)(context.clone()).await?;

        let secret = AndroidRunnerPrivateProtocol::make_secret()?;
        let nonce = AndroidRunnerPrivateProtocol::make_nonce()?;
        let expectation = AndroidRunnerHandshakeExpectation::new(
            artifact.manifest.build_identity.clone(),
            artifact.manifest.artifact_generation.clone(),
            context.token.clone(),
            nonce.clone(),
        )?;
        let user = AndroidDeviceUser::resolve(&context.adb_path, &serial, &parts.command_runner).await;
        let launch = AndroidRunnerLaunchRequest::new(AndroidRunnerLaunchRequestInit {
            adb_path: context.adb_path.clone(),
            serial: serial.clone(),
            guest_port: parts.guest_port,
            secret_base64: STANDARD.encode(&secret),
            nonce,
            generation_token: context.token.clone(),
            artifact_generation: artifact.manifest.artifact_generation.clone(),
            build_identity: artifact.manifest.build_identity.clone(),
            user,
        })?;
        let process = context.cleanup.start_runner(launch, &context.boot_identity)?;
        let connection = self
            .await_ready_connection(
                process.as_ref(),
                AndroidRunnerSessionOpenRequest {
                    adb_path: &context.adb_path,
                    runner: parts.command_runner.clone(),
                    serial: &serial,
                    guest_port: parts.guest_port,
                    expectation: &expectation,
                    secret: &secret,
                    policy,
                },
            )
            .await?;
        if !context.cleanup.attach_connection(connection.clone()) {
            connection.shutdown().await;
            return Err(TrailError::new(
                TrailErrorCode::SessionStale,
                "The Android Runner connection became stale during setup.",
            )
            .into());
        }
        Ok(connection)
    }

    /// The channel, or the process ending first. Whichever loses is dropped; a half-open channel
    /// closes itself.
    async fn await_ready_connection(
        &self,
        process: &dyn AndroidRunnerRunningProcess,
        request: AndroidRunnerSessionOpenRequest<'_>,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        let opening = self.parts.session_opener.open(request);
        tokio::select! {
            connection = opening => connection,
            ended = process.wait() => {
                let result = ended?;
                let outcome = AndroidRunnerInstrumentationOutcome::parse(&result.standard_output);
                let exit_reason = outcome.exit_reason(result.termination, &result.standard_error);
                let termination = match result.termination {
                    CommandTermination::Exited(code) => format!("exited({code})"),
                    CommandTermination::Signaled(signal) => format!("signaled({signal})"),
                };
                Err(AndroidRunnerLaunchError::ExitedBeforeReady {
                    exit_reason,
                    error: TrailError::new(
                        TrailErrorCode::RunnerUnavailable,
                        "The Android Runner process exited before its private channel was ready.",
                    )
                    .retryable(true)
                    .detail("termination", termination)
                    .detail("exitReason", exit_reason.as_str()),
                })
            }
        }
    }

    /// One Trail error for whatever a Runner setup failed with.
    pub fn map_setup_error(error: &AndroidRunnerLaunchError) -> TrailError {
        error.trail_error()
    }

    /// See `AndroidRunnerUserStorageState`.
    pub async fn user_storage_state<R: CommandRunner + ?Sized>(
        adb_path: &Path,
        serial: &str,
        runner: &R,
    ) -> AndroidRunnerUserStorageState {
        let mut command =
            AndroidCommand::new(adb_path.to_path_buf(), ["-s", serial, "shell", "getprop", "sys.user.0.ce_available"]);
        command.output_limit_bytes = 4 * 1024;
        let result = match runner.run(command, Duration::from_secs(10)).await {
            Ok(result) => result,
            Err(error) => {
                DEVICE_LOG.debug(
                    "android_user_storage_probe_failed",
                    &[("serial", LogValue::private(serial)), ("error.type", LogValue::private(error.code()))],
                );
                return AndroidRunnerUserStorageState::Unknown;
            }
        };
        if !result.termination.succeeded() {
            DEVICE_LOG.debug(
                "android_user_storage_probe_failed",
                &[
                    ("serial", LogValue::private(serial)),
                    ("termination", LogValue::private(format!("{:?}", result.termination))),
                ],
            );
            return AndroidRunnerUserStorageState::Unknown;
        }
        if result.standard_output.trim() == "true" {
            AndroidRunnerUserStorageState::Available
        } else {
            AndroidRunnerUserStorageState::Locked
        }
    }
}

/// Whether the user's credential-encrypted storage is available. A device with a screen lock keeps
/// it locked after boot until its user unlocks it, and Android refuses to start the Runner (not
/// direct-boot aware) until then. `Unknown` when the read failed (logged).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidRunnerUserStorageState {
    Available,
    Locked,
    Unknown,
}
