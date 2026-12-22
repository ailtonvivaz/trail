//! Puts the Runner on the device, keeping install probes off the hot path while fencing the cache by
//! the device's real boot ID.

use std::collections::HashSet;
use std::path::Path;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandResult, CommandRunner, CommandTermination};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};

use crate::artifact::{AndroidRunnerArtifact, AndroidRunnerArtifactManifest};
use trail_android::AndroidDeviceUser;
use trail_android::{AndroidShell, AndroidShellCommand, AndroidShellWord};

static LOG: Logger = Logger::new(Area::Android, "runner.artifact");

/// What `pm`/`cmd package` print when the shell may not cross into the user.
const USER_ACCESS_DENIED_MARKER: &str = "does not have permission to access user";
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const UNINSTALL_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidRunnerInstallTarget {
    pub serial: String,
    pub boot_identity: String,
    /// What tells two launches of one device apart when their `boot_identity` does not: an Emulator
    /// restored from a snapshot reports the boot ID saved with it, while its disk is the saved one,
    /// so an install made in an earlier launch is gone. `None` for a device that always boots.
    pub launch_identity: Option<String>,
}

impl AndroidRunnerInstallTarget {
    pub fn new(
        serial: impl Into<String>,
        boot_identity: impl Into<String>,
        launch_identity: Option<String>,
    ) -> TrailResult<Self> {
        let (serial, boot_identity) = (serial.into(), boot_identity.into());
        if serial.is_empty() || boot_identity.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Android Runner installation requires a device serial and boot identity.",
            ));
        }
        Ok(Self { serial, boot_identity, launch_identity })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidRunnerInstallOutcome {
    AlreadyInstalled,
    Installed,
    ReinstalledAfterSignatureConflict,
}

impl AndroidRunnerInstallOutcome {
    pub const ALL: [Self; 3] = [Self::AlreadyInstalled, Self::Installed, Self::ReinstalledAfterSignatureConflict];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::AlreadyInstalled => "alreadyInstalled",
            Self::Installed => "installed",
            Self::ReinstalledAfterSignatureConflict => "reinstalledAfterSignatureConflict",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|outcome| outcome.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidRunnerInstallReceipt {
    pub target: AndroidRunnerInstallTarget,
    pub artifact_generation: String,
    pub version_code: i64,
    pub outcome: AndroidRunnerInstallOutcome,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidRunnerInstallerError {
    #[error("{}", .0.message)]
    ProbeFailed(SafeDiagnostic),
    #[error("{}", .0.message)]
    InstallFailed(SafeDiagnostic),
    #[error("{}", .0.message)]
    UninstallFailed(SafeDiagnostic),
}

impl AndroidRunnerInstallerError {
    pub fn diagnostic(&self) -> &SafeDiagnostic {
        match self {
            Self::ProbeFailed(diagnostic) | Self::InstallFailed(diagnostic) | Self::UninstallFailed(diagnostic) => {
                diagnostic
            }
        }
    }
}

#[async_trait]
pub trait AndroidRunnerInstalling: Send + Sync {
    /// Leaves the artifact's Runner installed on the target. `force_reinstall` skips what is
    /// remembered and what the device reports, and installs.
    async fn ensure_installed(
        &self,
        artifact: &AndroidRunnerArtifact,
        target: &AndroidRunnerInstallTarget,
        adb_executable: &Path,
        timeout: Duration,
        force_reinstall: bool,
    ) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError>;

    /// Forgets every install remembered for `serial`.
    async fn invalidate(&self, serial: &str);
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct InstallKey {
    serial: String,
    boot_identity: String,
    launch_identity: Option<String>,
    artifact_generation: String,
    user: AndroidDeviceUser,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum InstalledPackageState {
    Absent,
    Installed { version_code: Option<i64> },
}

pub struct AndroidRunnerInstaller<R> {
    runner: R,
    installed: Mutex<HashSet<InstallKey>>,
}

impl<R: CommandRunner> AndroidRunnerInstaller<R> {
    pub fn new(runner: R) -> Self {
        Self { runner, installed: Mutex::new(HashSet::new()) }
    }

    fn remembered(&self) -> std::sync::MutexGuard<'_, HashSet<InstallKey>> {
        self.installed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn install(
        &self,
        artifact: &AndroidRunnerArtifact,
        target: &AndroidRunnerInstallTarget,
        adb: &Path,
        timeout: Duration,
        key: InstallKey,
    ) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError> {
        let manifest = &artifact.manifest;
        let mut install_arguments = vec!["-s".to_owned(), target.serial.clone(), "install".to_owned()];
        install_arguments.extend(key.user.arguments());
        install_arguments.extend(["-r", "-t", "-d"].map(str::to_owned));
        install_arguments.push(artifact.apk_path().to_string_lossy().into_owned());

        let install = self.run_adb(adb, install_arguments.clone(), timeout).await?;
        if install.termination.succeeded() {
            self.remembered().insert(key);
            return Ok(receipt(AndroidRunnerInstallOutcome::Installed, artifact, target));
        }

        let combined = format!("{}\n{}", install.standard_output, install.standard_error);
        if !combined.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
            return Err(install_error(&install, target, manifest));
        }

        // A stable signing key (one per machine locally, the release key in CI) normally makes this
        // unreachable. One uninstall/reinstall is safe because this package belongs exclusively to
        // Trail Runner, never to the app under test.
        let mut uninstall_arguments = vec!["-s".to_owned(), target.serial.clone(), "uninstall".to_owned()];
        uninstall_arguments.extend(key.user.arguments());
        uninstall_arguments.push(manifest.application_id.clone());
        let uninstall = self.run_adb(adb, uninstall_arguments, timeout.min(UNINSTALL_TIMEOUT)).await?;
        if !uninstall.termination.succeeded() {
            return Err(AndroidRunnerInstallerError::UninstallFailed(command_diagnostic(
                "android_runner_uninstall_failed",
                "The incompatible Android Runner package could not be removed.",
                &uninstall,
                &target.serial,
                &manifest.application_id,
                Vec::new(),
            )));
        }

        let retry = self.run_adb(adb, install_arguments, timeout).await?;
        if !retry.termination.succeeded() {
            return Err(install_error(&retry, target, manifest));
        }
        self.remembered().insert(key);
        Ok(receipt(AndroidRunnerInstallOutcome::ReinstalledAfterSignatureConflict, artifact, target))
    }

    async fn probe_installed_package(
        &self,
        serial: &str,
        application_id: &str,
        user: AndroidDeviceUser,
        adb: &Path,
        timeout: Duration,
    ) -> Result<InstalledPackageState, AndroidRunnerInstallerError> {
        let mut words: Vec<AndroidShellWord> = ["cmd", "package", "list", "packages"].map(Into::into).to_vec();
        words.extend(user.words());
        words.push("--show-versioncode".into());
        words.push(AndroidShellWord::value(application_id));
        let version_probe = self.run_adb(adb, shell_arguments(serial, words), timeout).await?;
        if version_probe.termination.succeeded() {
            return Ok(parse_package_list(&version_probe.standard_output, application_id));
        }

        // `cmd package ... --show-versioncode` is unavailable on some otherwise supported API
        // levels. The fallback distinguishes absence from probe transport failure; unknown version
        // intentionally causes a reinstall instead of a false cache hit.
        let mut words: Vec<AndroidShellWord> = ["pm", "list", "packages"].map(Into::into).to_vec();
        words.extend(user.words());
        words.push(AndroidShellWord::value(application_id));
        let fallback = self.run_adb(adb, shell_arguments(serial, words), timeout).await?;
        if fallback.termination.succeeded() {
            return Ok(parse_package_list(&fallback.standard_output, application_id));
        }
        // The shell may not act on this user at all (Secure Folder, a work profile): say so instead
        // of the generic probe failure, because no retry will help.
        let denied = [&version_probe, &fallback].iter().any(|result| {
            format!("{}\n{}", result.standard_output, result.standard_error).contains(USER_ACCESS_DENIED_MARKER)
        });
        if denied {
            return Err(AndroidRunnerInstallerError::ProbeFailed(command_diagnostic(
                "android_runner_user_access_denied",
                &format!(
                    "The Android shell is not allowed to manage apps for user {} \
                     (a second user such as Secure Folder or a work profile blocks it).",
                    user.id
                ),
                &fallback,
                serial,
                application_id,
                vec![DiagnosticField::new("androidUser", user.id.to_string())],
            )));
        }
        Err(AndroidRunnerInstallerError::ProbeFailed(command_diagnostic(
            "android_runner_install_probe_failed",
            "The installed Android Runner version could not be probed.",
            &fallback,
            serial,
            application_id,
            Vec::new(),
        )))
    }

    /// SHA-256 of the installed `base.apk`, read on the device (`pm path` + `sha256sum`, one shell
    /// round trip). `None` when it cannot be read: the caller then reinstalls rather than trust it.
    async fn probe_installed_digest(
        &self,
        serial: &str,
        application_id: &str,
        user: AndroidDeviceUser,
        adb: &Path,
        timeout: Duration,
    ) -> Result<Option<String>, AndroidRunnerInstallerError> {
        let script = format!(
            "f=$(pm path --user {} {} | sed -n 's|^package:||p' | grep '/base\\.apk$' | head -n 1); \
             [ -n \"$f\" ] && sha256sum \"$f\"",
            user.id,
            AndroidShell::quote_unless_plain(application_id),
        );
        let words = vec!["sh".into(), "-c".into(), AndroidShellWord::Value(script)];
        let result = self.run_adb(adb, shell_arguments(serial, words), timeout).await?;
        if !result.termination.succeeded() {
            LOG.debug("Android Runner installed APK digest unavailable; reinstall required", &[]);
            return Ok(None);
        }
        let digest = result
            .standard_output
            .split_whitespace()
            .next()
            .map(str::to_lowercase)
            .filter(|digest| digest.len() == 64 && digest.bytes().all(|byte| byte.is_ascii_hexdigit()));
        if digest.is_none() {
            LOG.debug("Android Runner installed APK digest malformed; reinstall required", &[]);
        }
        Ok(digest)
    }

    async fn run_adb(
        &self,
        executable: &Path,
        arguments: Vec<String>,
        timeout: Duration,
    ) -> Result<CommandResult, AndroidRunnerInstallerError> {
        self.runner.run(AndroidCommand::new(executable, arguments), timeout).await.map_err(|error| {
            LOG.debug("Android Runner ADB execution failed", &[("error", LogValue::private(&error))]);
            AndroidRunnerInstallerError::InstallFailed(SafeDiagnostic::new(
                "android_runner_adb_execution_failed",
                "An ADB command required by Android Runner installation failed.",
                vec![
                    DiagnosticField::new("executorCode", error.code()),
                    DiagnosticField::new("causeType", "CommandError"),
                ],
            ))
        })
    }
}

#[async_trait]
impl<R: CommandRunner> AndroidRunnerInstalling for AndroidRunnerInstaller<R> {
    async fn ensure_installed(
        &self,
        artifact: &AndroidRunnerArtifact,
        target: &AndroidRunnerInstallTarget,
        adb_executable: &Path,
        timeout: Duration,
        force_reinstall: bool,
    ) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError> {
        let manifest = &artifact.manifest;
        // One `am get-current-user` per ensure: the package commands below must name the user the
        // phone runs (Secure Folder / work profile make the shell's default user a forbidden one).
        let user = AndroidDeviceUser::resolve(adb_executable, &target.serial, &self.runner).await;
        let key = InstallKey {
            serial: target.serial.clone(),
            boot_identity: target.boot_identity.clone(),
            launch_identity: target.launch_identity.clone(),
            artifact_generation: manifest.artifact_generation.clone(),
            user,
        };
        if !force_reinstall && self.remembered().contains(&key) {
            return Ok(receipt(AndroidRunnerInstallOutcome::AlreadyInstalled, artifact, target));
        }

        if !force_reinstall {
            let state = self
                .probe_installed_package(
                    &target.serial,
                    &manifest.application_id,
                    user,
                    adb_executable,
                    timeout.min(PROBE_TIMEOUT),
                )
                .await?;
            if let InstalledPackageState::Installed { version_code } = state {
                if version_code.is_some_and(|installed| installed < manifest.version_code) {
                    return self.install(artifact, target, adb_executable, timeout, key).await;
                }
                // The app's own metadata provider is self-reported (the debug signing key is
                // public, so any app can claim the package name): the bytes on the device are what
                // count. One round trip, once per boot and artifact (the `installed` cache above),
                // compared with the digest the materializer already verified for the host artifact.
                let installed_digest = self
                    .probe_installed_digest(
                        &target.serial,
                        &manifest.application_id,
                        user,
                        adb_executable,
                        timeout.min(PROBE_TIMEOUT),
                    )
                    .await?;
                if installed_digest == Some(manifest.apk_sha256.to_lowercase()) {
                    self.remembered().insert(key);
                    return Ok(receipt(AndroidRunnerInstallOutcome::AlreadyInstalled, artifact, target));
                }
                LOG.debug("Android Runner installed APK digest does not match the artifact; reinstalling", &[]);
            }
        }

        self.install(artifact, target, adb_executable, timeout, key).await
    }

    async fn invalidate(&self, serial: &str) {
        self.remembered().retain(|key| key.serial != serial);
    }
}

fn shell_arguments(serial: &str, words: Vec<AndroidShellWord>) -> Vec<String> {
    let mut arguments = vec!["-s".to_owned(), serial.to_owned()];
    arguments.extend(AndroidShellCommand { words }.adb_arguments());
    arguments
}

fn parse_package_list(output: &str, application_id: &str) -> InstalledPackageState {
    let prefix = format!("package:{application_id}");
    for raw_line in output.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}']) {
        let line = raw_line.trim();
        let Some(rest) = line.strip_prefix(&prefix) else { continue };
        if !(rest.is_empty() || rest.starts_with(' ')) {
            continue;
        }
        let version_code = line.split_once("versionCode:").and_then(|(_, suffix)| {
            let digits: String = suffix.chars().take_while(|c| c.is_numeric()).collect();
            // No digits, or too many: the version is unknown.
            digits.parse().ok()
        });
        return InstalledPackageState::Installed { version_code };
    }
    InstalledPackageState::Absent
}

fn install_error(
    result: &CommandResult,
    target: &AndroidRunnerInstallTarget,
    manifest: &AndroidRunnerArtifactManifest,
) -> AndroidRunnerInstallerError {
    AndroidRunnerInstallerError::InstallFailed(command_diagnostic(
        "android_runner_install_failed",
        "The Android Runner APK could not be installed.",
        result,
        &target.serial,
        &manifest.application_id,
        Vec::new(),
    ))
}

fn command_diagnostic(
    code: &str,
    message: &str,
    result: &CommandResult,
    serial: &str,
    application_id: &str,
    extra_fields: Vec<DiagnosticField>,
) -> SafeDiagnostic {
    let termination = match result.termination {
        CommandTermination::Exited(status) => format!("exit:{status}"),
        CommandTermination::Signaled(signal) => format!("signal:{signal}"),
    };
    let mut fields = vec![
        DiagnosticField::new("deviceSerial", serial),
        DiagnosticField::new("applicationID", application_id),
        DiagnosticField::new("termination", termination),
    ];
    fields.extend(extra_fields);
    SafeDiagnostic::new(code, message, fields)
}

fn receipt(
    outcome: AndroidRunnerInstallOutcome,
    artifact: &AndroidRunnerArtifact,
    target: &AndroidRunnerInstallTarget,
) -> AndroidRunnerInstallReceipt {
    AndroidRunnerInstallReceipt {
        target: target.clone(),
        artifact_generation: artifact.manifest.artifact_generation.clone(),
        version_code: artifact.manifest.version_code,
        outcome,
    }
}
