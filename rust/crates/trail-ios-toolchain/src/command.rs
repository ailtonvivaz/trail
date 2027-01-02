use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};

use crate::tail_lines::{BoundedTailLineCollector, BoundedUtf8Collector};

pub const DEFAULT_OUTPUT_LIMIT_BYTES: usize = 16 * 1024 * 1024;

/// A program of a simulator's own system, such as its `launchctl`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorGuestProgram {
    pub udid: String,
    /// By name alone: the simulator finds it in its own folders.
    pub name: String,
    pub arguments: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorCommand {
    pub executable: String,
    pub arguments: Vec<String>,
    /// What the command line runs inside a simulator, for an executor that reaches it without
    /// `simctl`. Any other executor runs the line.
    pub guest_program: Option<SimulatorGuestProgram>,
    /// Set on top of the environment of this process.
    pub environment: BTreeMap<String, String>,
    pub standard_input: Option<Vec<u8>>,
    pub output_limit_bytes: usize,
}

impl SimulatorCommand {
    const LEADING_ARGUMENT_LIMIT: usize = 3;
    const LEADING_ARGUMENT_BYTE_LIMIT: usize = 64;

    pub fn new<S: Into<String>>(executable: impl Into<String>, arguments: impl IntoIterator<Item = S>) -> Self {
        Self {
            executable: executable.into(),
            arguments: arguments.into_iter().map(Into::into).collect(),
            guest_program: None,
            environment: BTreeMap::new(),
            standard_input: None,
            output_limit_bytes: DEFAULT_OUTPUT_LIMIT_BYTES,
        }
    }

    /// Runs a program inside a booted simulator. The command line is its `simctl spawn`.
    pub fn in_guest(xcrun: impl Into<String>, program: SimulatorGuestProgram) -> Self {
        let line = ["simctl", "spawn", &program.udid, &program.name].map(str::to_owned);
        let mut command = Self::new(xcrun, line.into_iter().chain(program.arguments.iter().cloned()));
        command.guest_program = Some(program);
        command
    }

    #[must_use]
    pub fn environment(mut self, environment: BTreeMap<String, String>) -> Self {
        self.environment = environment;
        self
    }

    #[must_use]
    pub fn standard_input(mut self, bytes: impl Into<Vec<u8>>) -> Self {
        self.standard_input = Some(bytes.into());
        self
    }

    #[must_use]
    pub fn output_limit_bytes(mut self, limit: usize) -> Self {
        self.output_limit_bytes = limit;
        self
    }

    /// The leading arguments that name what the command does, such as `simctl boot <udid>`, for a
    /// timeout error. It stops at the first argument that is not a plain word, so a URL, a path, a
    /// flag value or any secret passed later in the line never reaches an error.
    pub fn leading_arguments_for_diagnostics(&self) -> String {
        let plain = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-');
        self.arguments
            .iter()
            .take(Self::LEADING_ARGUMENT_LIMIT)
            .take_while(|argument| {
                argument.len() <= Self::LEADING_ARGUMENT_BYTE_LIMIT
                    && !argument.is_empty()
                    && argument.bytes().all(plain)
            })
            .map(String::as_str)
            .collect::<Vec<_>>()
            .join(" ")
    }

    pub fn diagnostic_details(&self) -> Vec<TrailErrorDetail> {
        let mut details = vec![TrailErrorDetail::new("executable", self.executable.clone())];
        let leading = self.leading_arguments_for_diagnostics();
        if !leading.is_empty() {
            details.push(TrailErrorDetail::new("arguments", leading));
        }
        details
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SimulatorCommandTermination {
    Exited(i32),
    Signaled(i32),
}

impl SimulatorCommandTermination {
    pub fn succeeded(self) -> bool {
        self == Self::Exited(0)
    }
}

/// As an error detail carries it: `exited(1)`, `signaled(9)`.
impl std::fmt::Display for SimulatorCommandTermination {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Exited(code) => write!(f, "exited({code})"),
            Self::Signaled(signal) => write!(f, "signaled({signal})"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorCommandResult {
    pub termination: SimulatorCommandTermination,
    pub standard_output: String,
    pub standard_error: String,
}

/// How much of a command's output [`SimulatorCommandExecuting::run_tail_lines`] keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TailLineBounds {
    pub max_lines: usize,
    pub max_line_bytes: usize,
    pub stderr_limit_bytes: usize,
}

impl TailLineBounds {
    pub(crate) fn validate(self, output_limit_bytes: usize, timeout: Duration) -> TrailResult<()> {
        let checks = [
            (self.max_lines > 0, "The maximum number of retained subprocess lines must be positive.", "maxLines"),
            (self.max_line_bytes > 0, "The maximum subprocess line size must be positive.", "maxLineBytes"),
            (self.stderr_limit_bytes > 0, "The subprocess standard-error limit must be positive.", "stderrLimitBytes"),
            (output_limit_bytes > 0, "The subprocess output limit must be positive.", "outputLimitBytes"),
            (!timeout.is_zero(), "The subprocess deadline must be positive.", "timeoutNanoseconds"),
        ];
        match checks.into_iter().find(|(valid, ..)| !valid) {
            Some((_, message, field)) => {
                Err(TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field))
            }
            None => Ok(()),
        }
    }
}

/// A bounded tail of line-oriented standard output from a Simulator command.
///
/// `retained_lines` is ordered from oldest to newest. `discarded_line_count` combines lines evicted
/// from either tail bound with lines that exceeded `max_line_bytes` while being read. Standard error
/// is retained as a UTF-8-decoded prefix limited by the caller.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorTailLineResult {
    pub termination: SimulatorCommandTermination,
    pub retained_lines: Vec<String>,
    pub standard_error: String,
    pub discarded_line_count: usize,
}

#[async_trait]
pub trait SimulatorCommandExecuting: Send + Sync {
    /// Runs a command to its end. A nonzero termination is data; a start failure and the deadline
    /// are errors. Dropping the future ends the process.
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult>;

    /// Runs a command while retaining only the newest complete standard-output lines.
    ///
    /// The default keeps the tail of a finished command, for fakes that only need `run`.
    async fn run_tail_lines(
        &self,
        command: SimulatorCommand,
        bounds: TailLineBounds,
        timeout: Duration,
    ) -> TrailResult<SimulatorTailLineResult> {
        bounds.validate(command.output_limit_bytes, timeout)?;
        let output_limit_bytes = command.output_limit_bytes;
        let result = self.run(command, timeout).await?;
        let mut tail = BoundedTailLineCollector::new(bounds.max_lines, bounds.max_line_bytes, output_limit_bytes);
        tail.consume(result.standard_output.as_bytes());
        tail.finish();
        let mut standard_error = BoundedUtf8Collector::new(bounds.stderr_limit_bytes);
        standard_error.consume(result.standard_error.as_bytes());
        Ok(SimulatorTailLineResult {
            termination: result.termination,
            discarded_line_count: tail.discarded_line_count(),
            retained_lines: tail.into_lines(),
            standard_error: standard_error.into_string(),
        })
    }

    /// Starts a command that stays up until it ends or [`SimulatorRunningCommand::terminate`].
    fn start(&self, command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand>;
}

pub type SharedCommandExecutor = Arc<dyn SimulatorCommandExecuting>;

#[async_trait]
pub trait SimulatorRunningCommand: Send + Sync {
    async fn wait(&self) -> TrailResult<SimulatorCommandResult>;

    /// Ends the process (interrupt, then terminate, then kill) and waits until it is gone. The
    /// result only when the command had already ended by itself.
    async fn terminate(&self) -> Option<SimulatorCommandResult>;
}
