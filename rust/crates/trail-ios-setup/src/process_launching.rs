//! One long-running tool spawned in a process group of its own (`xcodebuild -downloadPlatform`), so
//! a signal sent to the group reaches everything it started, and nothing of the daemon's.

use std::collections::BTreeMap;
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::watch;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::native;

/// After the child exits, a grandchild that kept a pipe open must not hold the output stream open
/// forever.
const OUTPUT_GRACE: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SetupProcessSpec {
    pub executable: String,
    pub arguments: Vec<String>,
    /// Added to (overriding) the daemon's own environment.
    pub environment: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SetupProcessStream {
    StandardOutput,
    StandardError,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SetupProcessChunk {
    pub stream: SetupProcessStream,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SetupProcessExit {
    Exited(i32),
    Signaled(i32),
}

/// A running process. `wait_for_exit` answers once it ended, then keeps answering the same value.
#[async_trait]
pub trait SetupProcessHandle: Send + Sync {
    /// Signals every process of the child's group, while the child lives.
    fn signal_group(&self, signal: i32);
    async fn wait_for_exit(&self) -> SetupProcessExit;
}

pub struct LaunchedSetupProcess {
    pub handle: Arc<dyn SetupProcessHandle>,
    /// Finishes when the process closed both streams (or shortly after it exited).
    pub output: EventStream<SetupProcessChunk>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, thiserror::Error)]
#[error("{executable} could not be started (errno {errno})")]
pub struct SetupProcessLaunchError {
    pub executable: String,
    pub errno: i32,
}

/// What setup spawns long-running tools through; tests inject a scripted fake. Called inside a Tokio
/// runtime.
pub trait SetupProcessLaunching: Send + Sync {
    fn launch(&self, spec: &SetupProcessSpec) -> Result<LaunchedSetupProcess, SetupProcessLaunchError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct PosixSetupProcessLauncher;

impl SetupProcessLaunching for PosixSetupProcessLauncher {
    fn launch(&self, spec: &SetupProcessSpec) -> Result<LaunchedSetupProcess, SetupProcessLaunchError> {
        let failed = |error: &std::io::Error| SetupProcessLaunchError {
            executable: spec.executable.clone(),
            errno: error.raw_os_error().unwrap_or(0),
        };
        let mut child = tokio::process::Command::new(&spec.executable)
            .args(&spec.arguments)
            .envs(&spec.environment)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .spawn()
            .map_err(|error| failed(&error))?;
        let (sender, output) = event_stream(Buffering::Unbounded);
        let readers = [
            child.stdout.take().map(|pipe| read(pipe, SetupProcessStream::StandardOutput, sender.clone())),
            child.stderr.take().map(|pipe| read(pipe, SetupProcessStream::StandardError, sender.clone())),
        ];
        let pid = child.id();
        let (exited, exit) = watch::channel(None);
        // Reaps the child even when nobody waits for it.
        tokio::spawn(async move {
            let status = match child.wait().await {
                Ok(status) => exit_of(status),
                Err(error) => {
                    LOG.debug("Waiting for the setup process failed", &[("error", LogValue::error(&error))]);
                    SetupProcessExit::Exited(255)
                }
            };
            exited.send_replace(Some(status));
            let mut readers: Vec<_> = readers.into_iter().flatten().collect();
            let drained = async {
                for reader in &mut readers {
                    if let Err(error) = reader.await {
                        LOG.debug("A setup output reader failed", &[("error", LogValue::error(&error))]);
                    }
                }
            };
            if tokio::time::timeout(OUTPUT_GRACE, drained).await.is_err() {
                for reader in &readers {
                    reader.abort();
                }
            }
        });
        Ok(LaunchedSetupProcess { handle: Arc::new(PosixSetupProcess { pid, exit }), output })
    }
}

fn exit_of(status: std::process::ExitStatus) -> SetupProcessExit {
    use std::os::unix::process::ExitStatusExt as _;
    match status.code() {
        Some(code) => SetupProcessExit::Exited(code),
        None => SetupProcessExit::Signaled(status.signal().unwrap_or(-1)),
    }
}

fn read(
    mut pipe: impl AsyncRead + Unpin + Send + 'static,
    stream: SetupProcessStream,
    sender: EventSender<SetupProcessChunk>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut buffer = vec![0; 64 * 1024];
        loop {
            match pipe.read(&mut buffer).await {
                Ok(0) => return,
                Ok(count) => {
                    sender.send(SetupProcessChunk { stream, data: buffer[..count].to_vec() });
                }
                Err(error) => {
                    LOG.debug("Reading the setup process failed", &[("error", LogValue::error(&error))]);
                    return;
                }
            }
        }
    })
}

struct PosixSetupProcess {
    pid: Option<u32>,
    exit: watch::Receiver<Option<SetupProcessExit>>,
}

#[async_trait]
impl SetupProcessHandle for PosixSetupProcess {
    fn signal_group(&self, signal: i32) {
        if self.exit.borrow().is_some() {
            return;
        }
        let Some(pid) = self.pid else { return };
        // The child leads its own group (pgid == pid).
        if let Err(error) = native::signal_process_group(pid, signal) {
            LOG.debug("Signalling the setup process group failed", &[("error", LogValue::error(&error))]);
        }
    }

    async fn wait_for_exit(&self) -> SetupProcessExit {
        let mut exit = self.exit.clone();
        let value = exit.wait_for(Option::is_some).await.map(|value| *value);
        match value {
            Ok(Some(exit)) => exit,
            // The reaping task is gone without an answer: the runtime is shutting down.
            _ => std::future::pending().await,
        }
    }
}
