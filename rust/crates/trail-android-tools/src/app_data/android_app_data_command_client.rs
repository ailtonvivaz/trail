//! The adb commands of an application data read, bounded and fenced to one boot.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandErrorKind, CommandResult, CommandRunner, SharedCommandRunner};
use trail_android::{
    AndroidScreenshotCommand, AndroidScreenshotCommandExecuting, AndroidScreenshotCommandExecutionError,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::AppDataLimits;
use trail_logging::{Area, LogValue, Logger};

use super::android_app_data_parsers::AndroidAppDataSourceToken;
use super::android_app_data_shell as shell;

static LOG: Logger = Logger::new(Area::Android, "app-data.command");

const DIAGNOSTIC_LIMIT_BYTES: usize = 256 * 1_024;
const TEXT_LIMIT_BYTES: usize = 1_024 * 1_024;

#[derive(Clone)]
pub struct AndroidAppDataCommandClient {
    pub adb_path: PathBuf,
    pub serial: String,
    pub expected_boot_identity: String,
    pub command_runner: SharedCommandRunner,
    /// Files are read as bytes, never as text.
    pub binary_executor: Arc<dyn AndroidScreenshotCommandExecuting>,
    pub timeout: Duration,
}

pub(super) fn exceeds_bound(relative_path: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("sourceId", relative_path)
        .detail("reason", "output_bound")
}

const FILE_BOUND: &str = "The Android App Data source exceeds the supported read bound.";

impl AndroidAppDataCommandClient {
    fn timeout(&self) -> Duration {
        self.timeout.max(Duration::from_nanos(1))
    }

    pub async fn text_result(
        &self,
        arguments: &[&str],
        output_limit_bytes: usize,
        operation: &str,
    ) -> TrailResult<CommandResult> {
        let arguments = ["-s", self.serial.as_str()].into_iter().chain(arguments.iter().copied());
        let mut command = AndroidCommand::new(&self.adb_path, arguments);
        command.output_limit_bytes = output_limit_bytes;
        self.command_runner.run(command, self.timeout()).await.map_err(|error| {
            if error.kind == CommandErrorKind::TimedOut {
                return TrailError::new(TrailErrorCode::Timeout, "The Android App Data command exceeded its deadline.")
                    .retryable(true)
                    .detail("operation", operation);
            }
            LOG.debug(
                "Android App Data command failed",
                &[("operation", LogValue::private(operation)), ("cause", LogValue::error(&error))],
            );
            self.transport_error(operation)
        })
    }

    pub async fn require_text(
        &self,
        arguments: &[&str],
        output_limit_bytes: usize,
        operation: &str,
    ) -> TrailResult<String> {
        let result = self.text_result(arguments, output_limit_bytes, operation).await?;
        self.require_success(&result, operation)?;
        Ok(result.standard_output)
    }

    fn require_success(&self, result: &CommandResult, operation: &str) -> TrailResult<()> {
        if result.termination.succeeded() {
            return Ok(());
        }
        if !result.standard_error.is_empty() {
            LOG.debug(
                "Android App Data command returned a failure",
                &[("operation", LogValue::private(operation)), ("stderr", LogValue::private(&result.standard_error))],
            );
        }
        Err(self.transport_error(operation))
    }

    pub async fn read_binary(
        &self,
        relative_path: &str,
        application_id: &str,
        maximum_bytes: usize,
    ) -> TrailResult<Vec<u8>> {
        AndroidAppDataSourceToken::validate_application_id(application_id)?;
        AndroidAppDataSourceToken::validate(relative_path)?;
        if !shell::is_allowed_file(relative_path) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android App Data source is outside the supported container roots.",
            )
            .detail("sourceId", relative_path));
        }
        let limit = maximum_bytes.clamp(1, AppDataLimits::MAXIMUM_FILE_BYTES);
        let read = shell::read_file_command(application_id, relative_path);
        let command = AndroidScreenshotCommand::new(
            &self.adb_path,
            ["-s", self.serial.as_str(), "exec-out", read.as_str()],
            limit,
            DIAGNOSTIC_LIMIT_BYTES,
        );
        let result = self.binary_executor.run(command, self.timeout()).await.map_err(|error| match error {
            AndroidScreenshotCommandExecutionError::TimedOut => {
                TrailError::new(TrailErrorCode::Timeout, "The Android App Data binary read exceeded its deadline.")
                    .retryable(true)
                    .detail("sourceId", relative_path)
            }
            AndroidScreenshotCommandExecutionError::OutputLimitExceeded => exceeds_bound(relative_path, FILE_BOUND),
            AndroidScreenshotCommandExecutionError::InvalidOutputLimit
            | AndroidScreenshotCommandExecutionError::SubprocessFailed => {
                LOG.debug(
                    "Android App Data binary read could not start",
                    &[("source", LogValue::private(relative_path)), ("cause", LogValue::error(&error))],
                );
                self.transport_error("read-binary")
            }
        })?;
        if result.standard_output_truncated || result.standard_error_truncated || result.standard_output.len() > limit {
            return Err(exceeds_bound(relative_path, FILE_BOUND));
        }
        if !result.termination.succeeded() {
            if !result.standard_error.is_empty() {
                LOG.debug(
                    "Android App Data binary read failed",
                    &[
                        ("source", LogValue::private(relative_path)),
                        ("stderr", LogValue::private(String::from_utf8_lossy(&result.standard_error))),
                    ],
                );
            }
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The requested Android App Data source is unavailable.",
            )
            .detail("reason", "not_listed")
            .detail("sourceId", relative_path));
        }
        Ok(result.standard_output)
    }

    pub async fn remote_file_exists(&self, relative_path: &str, application_id: &str) -> TrailResult<bool> {
        AndroidAppDataSourceToken::validate_application_id(application_id)?;
        AndroidAppDataSourceToken::validate(relative_path)?;
        if !shell::is_allowed_file(relative_path) {
            return Ok(false);
        }
        let probe = shell::file_exists_command(application_id, relative_path);
        let answer = self.require_text(&["shell", &probe], DIAGNOSTIC_LIMIT_BYTES, "app-data-file-exists").await?;
        match answer.trim() {
            "present" => Ok(true),
            "missing" | "outside" => Ok(false),
            _ => Err(self.transport_error("app-data-file-exists-protocol")),
        }
    }

    pub async fn list_container_directory(
        &self,
        relative_directory: &str,
        application_id: &str,
    ) -> TrailResult<CommandResult> {
        AndroidAppDataSourceToken::validate_application_id(application_id)?;
        if !shell::ALLOWED_DIRECTORIES.contains(&relative_directory) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android App Data directory is outside the supported container roots.",
            )
            .detail("sourceId", relative_directory));
        }
        let list = shell::list_directory_command(application_id, relative_directory);
        self.text_result(&["shell", &list], TEXT_LIMIT_BYTES, "app-data-list-directory").await
    }

    pub async fn verify_boot_fence(&self) -> TrailResult<()> {
        let output = self
            .require_text(&["shell", "cat", "/proc/sys/kernel/random/boot_id"], 4 * 1_024, "app-data-boot-fence")
            .await?;
        let actual = output.trim().to_lowercase();
        let expected = self.expected_boot_identity.to_lowercase();
        if !actual.is_empty() && actual == expected {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::DeviceChanged, "The Android device changed while App Data was being read.")
            .retryable(true)
            .detail("serial", self.serial.as_str())
            .detail("expectedBootIdentity", expected)
            .detail("actualBootIdentity", actual))
    }

    fn transport_error(&self, operation: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "ADB could not complete the Android App Data operation.",
        )
        .retryable(true)
        .detail("operation", operation)
        .detail("serial", self.serial.as_str())
    }
}
