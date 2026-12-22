//! A long-running host process (the scrcpy server, seen from `adb shell`): started once, waited for
//! or terminated, with bounded output.

use std::process::Stdio;
use std::sync::{Mutex, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use tokio::io::{AsyncRead, AsyncReadExt as _};
use tokio::sync::oneshot;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandTermination, mdns_overrides,
};
use trail_stream::SpawnLedger;

#[async_trait]
pub trait AndroidStreamRunningProcess: Send + Sync {
    /// How the process ended.
    async fn wait(&self) -> Result<CommandResult, CommandError>;
    /// Kills it and waits for it to be gone; `None` when it cannot be proven gone.
    async fn terminate(&self) -> Option<CommandResult>;
}

pub trait AndroidStreamProcessExecuting: Send + Sync {
    fn start(&self, command: AndroidCommand) -> Box<dyn AndroidStreamRunningProcess>;
}

type Exit = Shared<BoxFuture<'static, Result<CommandResult, CommandError>>>;

struct Subprocess {
    kill: Mutex<Option<oneshot::Sender<()>>>,
    exit: Exit,
}

#[async_trait]
impl AndroidStreamRunningProcess for Subprocess {
    async fn wait(&self) -> Result<CommandResult, CommandError> {
        self.exit.clone().await
    }

    async fn terminate(&self) -> Option<CommandResult> {
        let kill = self.kill.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(kill) = kill {
            // A process that already ended has nothing left to kill.
            let _ = kill.send(());
        }
        self.exit.clone().await.ok()
    }
}

/// Runs the command as a child process, killed when its handle is dropped.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidStreamSubprocessExecutor;

impl AndroidStreamProcessExecuting for AndroidStreamSubprocessExecutor {
    fn start(&self, command: AndroidCommand) -> Box<dyn AndroidStreamRunningProcess> {
        let (kill, killed) = oneshot::channel();
        let task = tokio::spawn(run(command.clone(), killed));
        let exit = task
            .map(move |result| {
                result.unwrap_or_else(|error| {
                    Err(CommandError::new(CommandErrorKind::SubprocessFailed, &command, Some(error.to_string())))
                })
            })
            .boxed()
            .shared();
        Box::new(Subprocess { kill: Mutex::new(Some(kill)), exit })
    }
}

async fn run(command: AndroidCommand, killed: oneshot::Receiver<()>) -> Result<CommandResult, CommandError> {
    let failed = |cause: String| CommandError::new(CommandErrorKind::SubprocessFailed, &command, Some(cause));
    let mut environment = mdns_overrides();
    environment.extend(command.environment.clone());
    SpawnLedger::shared().record_start(&command.executable.to_string_lossy(), &command.arguments);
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
    let status = async {
        tokio::select! {
            status = child.wait() => status,
            // A dropped handle kills the process too.
            _ = killed => {
                child.start_kill()?;
                child.wait().await
            }
        }
    };
    let (status, standard_output, standard_error) =
        tokio::join!(status, read_bounded(stdout, limit), read_bounded(stderr, limit));
    let status = status.map_err(|error| failed(error.to_string()))?;
    let termination = match status.code() {
        Some(code) => CommandTermination::Exited(code),
        // -1: the signal that ended it is not part of what callers read.
        None => CommandTermination::Signaled(-1),
    };
    Ok(CommandResult { termination, standard_output, standard_error })
}

/// The first `limit` bytes; the rest is drained so the process never blocks on a full pipe.
async fn read_bounded(mut pipe: impl AsyncRead + Unpin, limit: usize) -> String {
    let mut output = Vec::new();
    let mut chunk = [0_u8; 4_096];
    loop {
        match pipe.read(&mut chunk).await {
            Ok(0) => break,
            Ok(count) => {
                let room = limit.saturating_sub(output.len());
                output.extend_from_slice(&chunk[..count.min(room)]);
            }
            Err(error) => {
                trail_android::log::STREAM.debug(
                    "android_stream_process_output_failed",
                    &[("cause", trail_logging::LogValue::private(error))],
                );
                break;
            }
        }
    }
    String::from_utf8_lossy(&output).into_owned()
}
