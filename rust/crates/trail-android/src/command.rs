//! Host commands (`adb`, `emulator`): the command model, the runner trait tests replace, and the
//! subprocess runner.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::pin::Pin;
use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt};

pub const DEFAULT_OUTPUT_LIMIT_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidCommand {
    pub executable: PathBuf,
    pub arguments: Vec<String>,
    pub environment: BTreeMap<String, String>,
    pub output_limit_bytes: usize,
}

impl AndroidCommand {
    pub fn new<S: Into<String>>(executable: impl Into<PathBuf>, arguments: impl IntoIterator<Item = S>) -> Self {
        Self {
            executable: executable.into(),
            arguments: arguments.into_iter().map(Into::into).collect(),
            environment: BTreeMap::new(),
            output_limit_bytes: DEFAULT_OUTPUT_LIMIT_BYTES,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandTermination {
    Exited(i32),
    /// The signal that ended the process; -1 where the host does not say.
    Signaled(i32),
}

impl CommandTermination {
    pub fn succeeded(self) -> bool {
        self == Self::Exited(0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandResult {
    pub termination: CommandTermination,
    pub standard_output: String,
    pub standard_error: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandErrorKind {
    InvalidOutputLimit,
    InvalidEnvironmentKey,
    TimedOut,
    SubprocessFailed,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{message}{}", cause.as_ref().map(|cause| format!(" Cause: {cause}")).unwrap_or_default())]
pub struct CommandError {
    pub kind: CommandErrorKind,
    pub executable: PathBuf,
    pub message: &'static str,
    pub cause: Option<String>,
}

impl CommandError {
    pub fn new(kind: CommandErrorKind, command: &AndroidCommand, cause: Option<String>) -> Self {
        let message = match kind {
            CommandErrorKind::InvalidOutputLimit => "The Android host command output limit must be positive.",
            CommandErrorKind::InvalidEnvironmentKey => "An Android host command environment key is invalid.",
            CommandErrorKind::TimedOut => "The Android host command timed out.",
            CommandErrorKind::SubprocessFailed => "The Android host command could not be executed.",
        };
        Self { kind, executable: command.executable.clone(), message, cause }
    }

    pub fn code(&self) -> &'static str {
        match self.kind {
            CommandErrorKind::InvalidOutputLimit => "android_command_invalid_output_limit",
            CommandErrorKind::InvalidEnvironmentKey => "android_command_invalid_environment_key",
            CommandErrorKind::TimedOut => "android_command_timed_out",
            CommandErrorKind::SubprocessFailed => "android_command_subprocess_failed",
        }
    }
}

pub trait CommandRunner: Send + Sync {
    fn run(
        &self,
        command: AndroidCommand,
        timeout: Duration,
    ) -> impl Future<Output = Result<CommandResult, CommandError>> + Send;
}

type MdnsIntent = Arc<dyn Fn() -> bool + Send + Sync>;

static MDNS_INTENT: Mutex<Option<MdnsIntent>> = Mutex::new(None);

/// The daemon binds, once at startup, how to ask whether the user asked for Wi-Fi.
pub fn bind_mdns_intent(intent: impl Fn() -> bool + Send + Sync + 'static) {
    *MDNS_INTENT.lock().unwrap_or_else(PoisonError::into_inner) = Some(Arc::new(intent));
}

/// The environment every child gets so an adb it starts (a `start-server`, or any `adb` command
/// that finds no server) does not browse mDNS, which makes macOS ask the user for Local Network on
/// Trail's behalf. mDNS is on only after the user's Wi-Fi gesture; nothing bound means off, so a
/// process that never bound it is safe by default. A server another program started is not
/// affected.
///
/// `ADB_MDNS=0` turns adb's mDNS off; `ADB_MDNS_OPENSCREEN=0` keeps the other backend off too.
/// Empty once the user opted in, so the person's own environment decides then.
pub fn mdns_overrides() -> BTreeMap<String, String> {
    let intent = MDNS_INTENT.lock().unwrap_or_else(PoisonError::into_inner).clone();
    if intent.is_some_and(|allowed| allowed()) {
        return BTreeMap::new();
    }
    ["ADB_MDNS", "ADB_MDNS_OPENSCREEN"].into_iter().map(|key| (key.to_owned(), "0".to_owned())).collect()
}

/// Runs commands as child processes, killed at the deadline or when the caller stops waiting.
#[derive(Debug, Clone, Copy, Default)]
pub struct SubprocessRunner;

impl CommandRunner for SubprocessRunner {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        if command.output_limit_bytes == 0 {
            return Err(CommandError::new(CommandErrorKind::InvalidOutputLimit, &command, None));
        }
        match tokio::time::timeout(timeout, execute(&command)).await {
            Ok(result) => result,
            Err(_) => Err(CommandError::new(CommandErrorKind::TimedOut, &command, None)),
        }
    }
}

async fn execute(command: &AndroidCommand) -> Result<CommandResult, CommandError> {
    // The command's own environment wins over the Local Network default.
    let mut environment = mdns_overrides();
    environment.extend(command.environment.clone());
    if let Some(key) = environment.keys().find(|key| key.is_empty() || key.contains(['=', '\0'])) {
        return Err(CommandError::new(CommandErrorKind::InvalidEnvironmentKey, command, Some(key.clone())));
    }
    let failed = |cause: String| CommandError::new(CommandErrorKind::SubprocessFailed, command, Some(cause));
    let mut child = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(environment)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|error| failed(error.to_string()))?;
    let stdout = child.stdout.take().ok_or_else(|| failed("no standard output pipe".to_owned()))?;
    let stderr = child.stderr.take().ok_or_else(|| failed("no standard error pipe".to_owned()))?;
    let limit = command.output_limit_bytes;
    let (mut standard_output, mut standard_error) =
        tokio::try_join!(read_bounded(stdout, limit), read_bounded(stderr, limit)).map_err(&failed)?;
    if cfg!(windows) && !command.arguments.iter().any(|argument| argument == "exec-out") {
        standard_output = device_lines(standard_output);
        standard_error = device_lines(standard_error);
    }
    let status = child.wait().await.map_err(|error| failed(error.to_string()))?;
    let termination = match status.code() {
        Some(code) => CommandTermination::Exited(code),
        None => CommandTermination::Signaled(signal(status)),
    };
    Ok(CommandResult { termination, standard_output, standard_error })
}

/// The lines as the device wrote them. On Windows adb puts a carriage return before every line feed it
/// passes on, except for `exec-out`.
fn device_lines(output: String) -> String {
    if output.contains("\r\n") { output.replace("\r\n", "\n") } else { output }
}

async fn read_bounded(pipe: impl AsyncRead + Unpin, limit: usize) -> Result<String, String> {
    let mut output = Vec::new();
    pipe.take(limit as u64 + 1).read_to_end(&mut output).await.map_err(|error| error.to_string())?;
    if output.len() > limit {
        return Err(format!("output exceeded {limit} bytes"));
    }
    Ok(String::from_utf8_lossy(&output).into_owned())
}

#[cfg(unix)]
pub(crate) fn signal(status: std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    status.signal().unwrap_or(-1)
}

#[cfg(not(unix))]
pub(crate) fn signal(_status: std::process::ExitStatus) -> i32 {
    -1
}

/// [`CommandRunner`] behind a pointer, for the types that keep the runner their owner chose.
pub trait DynCommandRunner: Send + Sync {
    fn run_boxed<'a>(
        &'a self,
        command: AndroidCommand,
        timeout: Duration,
    ) -> Pin<Box<dyn Future<Output = Result<CommandResult, CommandError>> + Send + 'a>>;
}

impl<R: CommandRunner> DynCommandRunner for R {
    fn run_boxed<'a>(
        &'a self,
        command: AndroidCommand,
        timeout: Duration,
    ) -> Pin<Box<dyn Future<Output = Result<CommandResult, CommandError>> + Send + 'a>> {
        Box::pin(self.run(command, timeout))
    }
}

pub type SharedCommandRunner = Arc<dyn DynCommandRunner>;

// For any lifetime of the trait object: a future that borrows a shared runner stays `Send` for its caller.
impl CommandRunner for Arc<dyn DynCommandRunner + '_> {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        (**self).run_boxed(command, timeout).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_adb_ended_for_windows_read_as_the_device_wrote_them() {
        assert_eq!(device_lines("one\r\ntwo\r\n".to_owned()), "one\ntwo\n");
        // What the device ended with a carriage return of its own keeps it.
        assert_eq!(device_lines("one\r\r\ntwo".to_owned()), "one\r\ntwo");
    }
}
