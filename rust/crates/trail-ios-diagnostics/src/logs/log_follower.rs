//! The native forward stream of a Simulator's log: `simctl spawn … log stream` as a child process.

use std::process::{ExitStatus, Stdio};
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::process::Child;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::Subscription;
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::LogValue;
use trail_stream::SpawnLedger;

use super::LOG;
use super::follow_subscription::{Emitter, EmitterKind, subscription};
use super::line_framer::{FramedLine, LineFramer};
use crate::native;

const MAXIMUM_STANDARD_ERROR_BYTES: usize = 64 * 1_024;
const INTERRUPT_GRACE: Duration = Duration::from_secs(1);
const TERMINATE_GRACE: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosSimulatorLogSourceEvent {
    Line(String),
    Dropped { count: i64, reason: LogFollowSourceDropReason },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogFollowSourceDropReason {
    BufferOverflow,
    OversizedLine,
}

#[async_trait]
pub trait IosSimulatorLogFollowing: Send + Sync {
    /// Starts `command` and delivers its output line by line until it exits or is closed.
    async fn open(
        &self,
        command: SimulatorCommand,
        maximum_line_bytes: usize,
        buffer_capacity: usize,
    ) -> TrailResult<Subscription<IosSimulatorLogSourceEvent>>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SubprocessIosSimulatorLogFollower;

#[async_trait]
impl IosSimulatorLogFollowing for SubprocessIosSimulatorLogFollower {
    async fn open(
        &self,
        command: SimulatorCommand,
        maximum_line_bytes: usize,
        buffer_capacity: usize,
    ) -> TrailResult<Subscription<IosSimulatorLogSourceEvent>> {
        if maximum_line_bytes == 0 || buffer_capacity == 0 {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Log follow source bounds must be positive."));
        }
        let kind = EmitterKind {
            overflow: |count| {
                Ok(IosSimulatorLogSourceEvent::Dropped { count, reason: LogFollowSourceDropReason::BufferOverflow })
            },
            undeliverable: "The native log source overflow could not be delivered.",
        };
        Ok(subscription(buffer_capacity, kind, move |mut emitter, stop| async move {
            let error = tokio::select! {
                biased;
                () = stop.cancelled() => None,
                outcome = follow(&command, maximum_line_bytes, &mut emitter) => outcome.err(),
            };
            emitter.finish(error);
        }))
    }
}

/// A child process that is interrupted, then terminated, then killed when it is dropped before it
/// exited by itself.
struct OwnedChild(Option<Child>);

impl Drop for OwnedChild {
    fn drop(&mut self) {
        if let Some(child) = self.0.take()
            && let Ok(runtime) = tokio::runtime::Handle::try_current()
        {
            runtime.spawn(tear_down(child));
        }
    }
}

async fn tear_down(mut child: Child) {
    for (signal, grace) in [(libc::SIGINT, INTERRUPT_GRACE), (libc::SIGTERM, TERMINATE_GRACE)] {
        let Some(pid) = child.id() else { return };
        if let Err(error) = native::send_signal(pid, signal) {
            LOG.debug("Could not signal the log stream", &[("cause", LogValue::error(&error))]);
        }
        if tokio::time::timeout(grace, child.wait()).await.is_ok() {
            return;
        }
    }
    if let Err(error) = child.kill().await {
        LOG.debug("Could not kill the log stream", &[("cause", LogValue::error(&error))]);
    }
}

fn execution_failure(command: &SimulatorCommand, error: &std::io::Error) -> TrailError {
    LOG.debug("The log stream could not be executed", &[("cause", LogValue::error(error))]);
    TrailError {
        details: command.diagnostic_details(),
        ..TrailError::new(TrailErrorCode::Internal, "The subprocess could not be executed.")
    }
}

async fn follow(
    command: &SimulatorCommand,
    maximum_line_bytes: usize,
    emitter: &mut Emitter<IosSimulatorLogSourceEvent>,
) -> TrailResult<()> {
    if let Some(key) = command.environment.keys().find(|key| key.is_empty() || key.contains(['=', '\0'])) {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A subprocess environment key is invalid.")
            .detail("environmentKey", key));
    }
    SpawnLedger::shared().record_start(&command.executable, &command.arguments);
    let child = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(&command.environment)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .map_err(|error| execution_failure(command, &error))?;
    let mut child = OwnedChild(Some(child));
    let Some(process) = child.0.as_mut() else { return Ok(()) };
    let (stdout, stderr) = (process.stdout.take(), process.stderr.take());

    let lines = async {
        let mut framer = LineFramer::new(maximum_line_bytes);
        let mut emit = |line| {
            emitter.emit(match line {
                FramedLine::Line(line) => IosSimulatorLogSourceEvent::Line(line),
                FramedLine::Oversized => {
                    IosSimulatorLogSourceEvent::Dropped { count: 1, reason: LogFollowSourceDropReason::OversizedLine }
                }
            });
        };
        read_chunks(stdout, |bytes| framer.consume(bytes, &mut emit)).await?;
        if let Some(line) = framer.finish() {
            emit(line);
        }
        std::io::Result::Ok(())
    };
    let errors = async {
        let mut kept = Vec::new();
        read_chunks(stderr, |bytes| {
            let room = MAXIMUM_STANDARD_ERROR_BYTES - kept.len();
            kept.extend_from_slice(&bytes[..bytes.len().min(room)]);
        })
        .await?;
        std::io::Result::Ok(String::from_utf8_lossy(&kept).into_owned())
    };
    let (_, standard_error) = tokio::try_join!(lines, errors).map_err(|error| execution_failure(command, &error))?;
    let status = process.wait().await.map_err(|error| execution_failure(command, &error))?;
    child.0 = None;
    exit_result(status, &standard_error)
}

async fn read_chunks(pipe: Option<impl AsyncRead + Unpin>, mut consume: impl FnMut(&[u8])) -> std::io::Result<()> {
    let mut pipe = pipe.ok_or_else(|| std::io::Error::other("the child has no output pipe"))?;
    let mut buffer = vec![0; 64 * 1_024];
    loop {
        let count = pipe.read(&mut buffer).await?;
        if count == 0 {
            return Ok(());
        }
        consume(&buffer[..count]);
    }
}

fn exit_result(status: ExitStatus, standard_error: &str) -> TrailResult<()> {
    use std::os::unix::process::ExitStatusExt as _;
    match status.code() {
        Some(0) => Ok(()),
        Some(code) => Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator log stream exited unexpectedly.",
        )
        .retryable(true)
        .detail("exitCode", code.to_string())
        .detail("stderr", standard_error.chars().take(4_096).collect::<String>())),
        None => Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator log stream was terminated unexpectedly.",
        )
        .retryable(true)
        .detail("signal", status.signal().unwrap_or(-1).to_string())),
    }
}
