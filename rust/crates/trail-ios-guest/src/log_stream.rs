//! A running `simctl spawn <udid> log stream …`, its output read line by line as it arrives.

use std::process::Stdio;
use std::sync::Arc;

use tokio::io::AsyncReadExt;
use tokio::process::Child;
use tokio::sync::Notify;
use trail_base::{
    Buffering, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode, throwing_event_stream,
};
use trail_ios_toolchain::{LOG, SimulatorCommand};
use trail_logging::LogValue;

use crate::line_splitter::LineSplitter;
use crate::native;

/// A line longer than this is cut; log lines are a few KB.
pub const MAXIMUM_LOG_LINE_BYTES: usize = 1_024 * 1_024;

pub struct IosSimulatorLogStream {
    /// Every line the process prints, in order; ends when the process exits (with an error when it
    /// could not start or exited with a failure) or after [`stop`](Self::stop). Dropping it ends
    /// the process.
    pub lines: ThrowingEventStream<String, TrailError>,
    stop: Arc<dyn Fn() + Send + Sync>,
}

impl IosSimulatorLogStream {
    pub fn new(lines: ThrowingEventStream<String, TrailError>, stop: impl Fn() + Send + Sync + 'static) -> Self {
        Self { lines, stop: Arc::new(stop) }
    }

    /// Ends the process; `lines` finishes. Idempotent.
    pub fn stop(&self) {
        (self.stop)();
    }

    /// [`stop`](Self::stop), for an owner that hands `lines` to another task.
    pub fn stopper(&self) -> Arc<dyn Fn() + Send + Sync> {
        Arc::clone(&self.stop)
    }
}

pub trait IosSimulatorLogStreamLaunching: Send + Sync {
    fn launch(&self, command: SimulatorCommand) -> IosSimulatorLogStream;
}

/// `log stream` as a child process: everything that arrived is handed over at once, so a chatty
/// process (VoiceOver's `vot` logs ~150 lines a second) is read as fast as it writes, and a quiet
/// one still delivers its last line at once. It runs on the current Tokio runtime.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosSimulatorLogStreamLauncher;

impl IosSimulatorLogStreamLaunching for IosSimulatorLogStreamLauncher {
    fn launch(&self, command: SimulatorCommand) -> IosSimulatorLogStream {
        let (sender, lines) = throwing_event_stream(Buffering::Unbounded);
        let stopped = Arc::new(Notify::new());
        let terminated = Arc::clone(&stopped);
        sender.on_termination(move |_| terminated.notify_one());
        let stop = Arc::clone(&stopped);
        let finisher = sender.clone();
        tokio::spawn(follow(command, sender, stopped));
        IosSimulatorLogStream::new(lines, move || {
            stop.notify_one();
            finisher.finish();
        })
    }
}

async fn follow(command: SimulatorCommand, sender: ThrowingEventSender<String, TrailError>, stop: Arc<Notify>) {
    let spawned = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(&command.environment)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(error) => {
            LOG.debug("Simulator log stream could not start", &[("cause", LogValue::error(&error))]);
            sender.fail(TrailError {
                details: command.diagnostic_details(),
                ..TrailError::new(TrailErrorCode::Internal, "The subprocess could not be executed.")
            });
            return;
        }
    };
    let ended = tokio::select! {
        status = read_to_exit(&mut child, &sender) => Some(status),
        () = stop.notified() => None,
    };
    match ended {
        Some(Ok(status)) => match status.code() {
            Some(code) if code != 0 => sender.fail(
                TrailError::new(TrailErrorCode::HostTransportUnavailable, "The iOS Simulator log stream ended.")
                    .detail("status", code.to_string()),
            ),
            _ => sender.finish(),
        },
        Some(Err(error)) => {
            LOG.debug("Simulator log stream tail unreadable", &[("cause", LogValue::error(&error))]);
            sender.finish();
        }
        None => {
            sender.finish();
            interrupt(child).await;
        }
    }
}

async fn read_to_exit(
    child: &mut Child,
    sender: &ThrowingEventSender<String, TrailError>,
) -> std::io::Result<std::process::ExitStatus> {
    if let Some(mut output) = child.stdout.take() {
        let mut splitter = LineSplitter::new(MAXIMUM_LOG_LINE_BYTES);
        let mut buffer = vec![0; 64 * 1024];
        loop {
            let count = match output.read(&mut buffer).await {
                Ok(count) => count,
                Err(error) => {
                    LOG.debug("Simulator log stream tail unreadable", &[("cause", LogValue::error(&error))]);
                    0
                }
            };
            if count == 0 {
                break;
            }
            splitter.push(&buffer[..count], |line| {
                sender.send(line);
            });
        }
        if let Some(line) = splitter.flush() {
            sender.send(line);
        }
    }
    child.wait().await
}

async fn interrupt(mut child: Child) {
    if let Some(pid) = child.id()
        && let Err(error) = native::send_signal(pid, libc::SIGINT)
    {
        LOG.debug("Could not interrupt the Simulator log stream", &[("cause", LogValue::error(&error))]);
    }
    if let Err(error) = child.wait().await {
        LOG.debug("Could not wait for the Simulator log stream", &[("cause", LogValue::error(&error))]);
    }
}
