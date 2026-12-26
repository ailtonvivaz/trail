use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin};
use tokio::sync::{oneshot, watch};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_stream::SpawnLedger;

use crate::LOG;
use crate::command::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand, SimulatorTailLineResult, TailLineBounds,
};
use crate::deadline::with_trail_timeout;
#[cfg(unix)]
use crate::native;
use crate::tail_lines::{BoundedTailLineCollector, BoundedUtf8Collector};

#[cfg(unix)]
const INTERRUPT_GRACE: Duration = Duration::from_secs(2);
#[cfg(unix)]
const TERMINATE_GRACE: Duration = Duration::from_secs(5);
const READ_BUFFER_BYTES: usize = 64 * 1024;

/// The system's `tar`, by its full path.
pub fn tar_program() -> String {
    if cfg!(windows) {
        let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".to_owned());
        format!(r"{root}\System32\tar.exe")
    } else {
        "/usr/bin/tar".to_owned()
    }
}

/// Runs commands as child processes, each in a process group of its own. A command whose caller
/// stops waiting is asked to end, and killed when it does not.
#[derive(Debug, Clone, Copy, Default)]
pub struct SubprocessCommandExecutor;

#[async_trait]
impl SimulatorCommandExecuting for SubprocessCommandExecutor {
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        with_trail_timeout(timeout, "subprocess", command.diagnostic_details(), execute(&command, None)).await
    }

    async fn run_tail_lines(
        &self,
        command: SimulatorCommand,
        bounds: TailLineBounds,
        timeout: Duration,
    ) -> TrailResult<SimulatorTailLineResult> {
        bounds.validate(command.output_limit_bytes, timeout)?;
        with_trail_timeout(
            timeout,
            "subprocess-tail-lines",
            command.diagnostic_details(),
            execute_tail_lines(&command, bounds),
        )
        .await
    }

    fn start(&self, command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        let (finished, result) = watch::channel(None);
        let (cancel, mut cancelled) = watch::channel(false);
        tokio::spawn(async move {
            let (gone, torn_down) = oneshot::channel();
            let ended = tokio::select! {
                biased;
                outcome = execute(&command, Some(gone)) => Some(outcome),
                // An error means the handle is gone; the command then runs to its end by itself.
                Ok(_) = cancelled.wait_for(|cancelled| *cancelled) => None,
            };
            let outcome = match ended {
                Some(outcome) => outcome,
                None => {
                    // Nothing is ever sent: the sender is dropped once the process is gone, or
                    // with the command when there was no process yet.
                    let _ = torn_down.await;
                    Err(TrailError {
                        details: command.diagnostic_details(),
                        ..TrailError::new(TrailErrorCode::Cancelled, "The subprocess was cancelled.")
                    })
                }
            };
            // Nobody may be waiting any more.
            let _ = finished.send(Some(outcome));
        });
        Arc::new(RunningCommand { result, cancel })
    }
}

struct RunningCommand {
    result: watch::Receiver<Option<TrailResult<SimulatorCommandResult>>>,
    cancel: watch::Sender<bool>,
}

impl RunningCommand {
    async fn outcome(&self) -> TrailResult<SimulatorCommandResult> {
        let mut result = self.result.clone();
        let outcome = result.wait_for(Option::is_some).await.map(|value| value.clone());
        outcome
            .ok()
            .flatten()
            .unwrap_or_else(|| Err(TrailError::new(TrailErrorCode::Internal, "The subprocess ended without a result.")))
    }
}

#[async_trait]
impl SimulatorRunningCommand for RunningCommand {
    async fn wait(&self) -> TrailResult<SimulatorCommandResult> {
        self.outcome().await
    }

    async fn terminate(&self) -> Option<SimulatorCommandResult> {
        self.cancel.send_replace(true);
        self.outcome().await.ok()
    }
}

/// A child that is asked to end when it is dropped before it was waited for.
struct OwnedChild {
    child: Option<Child>,
    /// Dropped once the process is gone.
    gone: Option<oneshot::Sender<()>>,
}

impl OwnedChild {
    async fn wait(mut self) -> std::io::Result<SimulatorCommandTermination> {
        let Some(child) = self.child.as_mut() else { return Err(std::io::Error::other("the child is gone")) };
        let status = child.wait().await?;
        self.child = None;
        Ok(match status.code() {
            Some(code) => SimulatorCommandTermination::Exited(code),
            None => SimulatorCommandTermination::Signaled(signal(status)),
        })
    }
}

impl Drop for OwnedChild {
    fn drop(&mut self) {
        let Some(child) = self.child.take() else { return };
        let gone = self.gone.take();
        // Without a runtime there is nobody to wait, and dropping the child kills it.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                tear_down(child).await;
                drop(gone);
            });
        }
    }
}

#[cfg(unix)]
fn signal(status: std::process::ExitStatus) -> i32 {
    std::os::unix::process::ExitStatusExt::signal(&status).unwrap_or(-1)
}

/// Windows has no signals: every process that ended has an exit code.
#[cfg(not(unix))]
fn signal(_: std::process::ExitStatus) -> i32 {
    -1
}

/// Interrupt, then terminate, then kill: a recording closes its file on an interrupt. Windows only
/// has the last one.
async fn tear_down(mut child: Child) {
    #[cfg(unix)]
    for (signal, grace) in [(libc::SIGINT, INTERRUPT_GRACE), (libc::SIGTERM, TERMINATE_GRACE)] {
        let Some(pid) = child.id() else { return };
        if let Err(error) = native::send_signal(pid, signal) {
            LOG.debug("Could not signal a cancelled subprocess", &[("cause", LogValue::error(&error))]);
        }
        if tokio::time::timeout(grace, child.wait()).await.is_ok() {
            return;
        }
    }
    if let Err(error) = child.kill().await {
        LOG.debug("Could not kill a cancelled subprocess", &[("cause", LogValue::error(&error))]);
    }
}

fn failed(command: &SimulatorCommand, error: &std::io::Error) -> TrailError {
    LOG.debug(
        "A subprocess could not be executed",
        &[("executable", LogValue::private(&command.executable)), ("cause", LogValue::error(error))],
    );
    TrailError {
        details: command.diagnostic_details(),
        ..TrailError::new(TrailErrorCode::Internal, "The subprocess could not be executed.")
    }
}

fn spawn(command: &SimulatorCommand) -> TrailResult<Child> {
    if let Some(key) = command.environment.keys().find(|key| key.is_empty() || key.contains(['=', '\0'])) {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A subprocess environment key is invalid.")
            .detail("environmentKey", key));
    }
    let mut process = tokio::process::Command::new(&command.executable);
    #[cfg(unix)]
    process.process_group(0);
    // No console window of its own.
    #[cfg(windows)]
    process.creation_flags(0x0800_0000);
    process
        .args(&command.arguments)
        .envs(&command.environment)
        .stdin(if command.standard_input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|error| failed(command, &error))
}

async fn execute(command: &SimulatorCommand, gone: Option<oneshot::Sender<()>>) -> TrailResult<SimulatorCommandResult> {
    SpawnLedger::shared()
        .measure(&command.executable, &command.arguments, async {
            let mut child = spawn(command)?;
            let (stdin, stdout, stderr) = (child.stdin.take(), child.stdout.take(), child.stderr.take());
            let child = OwnedChild { child: Some(child), gone };
            let limit = command.output_limit_bytes;
            // A command that is fed input keeps a prefix of what it writes; any other one fails
            // when it writes more than its limit.
            let truncates = command.standard_input.is_some();
            let (_, standard_output, standard_error) = tokio::try_join!(
                feed(stdin, command.standard_input.as_deref()),
                read_text(stdout, limit, truncates),
                read_text(stderr, limit, truncates),
            )
            .map_err(|error| failed(command, &error))?;
            let termination = child.wait().await.map_err(|error| failed(command, &error))?;
            Ok(SimulatorCommandResult { termination, standard_output, standard_error })
        })
        .await
}

async fn feed(stdin: Option<ChildStdin>, bytes: Option<&[u8]>) -> std::io::Result<()> {
    if let (Some(mut stdin), Some(bytes)) = (stdin, bytes) {
        stdin.write_all(bytes).await?;
        stdin.shutdown().await?;
    }
    Ok(())
}

async fn read_text(pipe: Option<impl AsyncRead + Unpin>, limit: usize, truncates: bool) -> std::io::Result<String> {
    let mut collector = BoundedUtf8Collector::new(limit);
    let mut total = 0;
    drain(pipe, |bytes| {
        total += bytes.len();
        collector.consume(bytes);
        if total > limit && !truncates {
            Err(std::io::Error::other(format!("output exceeded {limit} bytes")))
        } else {
            Ok(())
        }
    })
    .await?;
    Ok(collector.into_string())
}

async fn drain(
    pipe: Option<impl AsyncRead + Unpin>,
    mut consume: impl FnMut(&[u8]) -> std::io::Result<()>,
) -> std::io::Result<()> {
    let mut pipe = pipe.ok_or_else(|| std::io::Error::other("the child has no output pipe"))?;
    let mut buffer = vec![0; READ_BUFFER_BYTES];
    loop {
        let count = pipe.read(&mut buffer).await?;
        if count == 0 {
            return Ok(());
        }
        consume(&buffer[..count])?;
    }
}

async fn execute_tail_lines(
    command: &SimulatorCommand,
    bounds: TailLineBounds,
) -> TrailResult<SimulatorTailLineResult> {
    SpawnLedger::shared()
        .measure(&command.executable, &command.arguments, async {
            let mut child = spawn(command)?;
            // `log show` does not need input, and a closed pipe keeps a child that probes it from
            // waiting.
            drop(child.stdin.take());
            let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
            let child = OwnedChild { child: Some(child), gone: None };
            let mut tail =
                BoundedTailLineCollector::new(bounds.max_lines, bounds.max_line_bytes, command.output_limit_bytes);
            let (_, standard_error) = tokio::try_join!(
                drain(stdout, |bytes| {
                    tail.consume(bytes);
                    Ok(())
                }),
                read_text(stderr, bounds.stderr_limit_bytes, true),
            )
            .map_err(|error| failed(command, &error))?;
            tail.finish();
            let termination = child.wait().await.map_err(|error| failed(command, &error))?;
            Ok(SimulatorTailLineResult {
                termination,
                discarded_line_count: tail.discarded_line_count(),
                retained_lines: tail.into_lines(),
                standard_error,
            })
        })
        .await
}
