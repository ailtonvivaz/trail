//! A running command that reads its standard input until it is closed.

use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;
use trail_android::command::{AndroidCommand, mdns_overrides};
use trail_android::log::DEVICE as LOG;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_stream::SpawnLedger;

/// How long a command has to end by itself once its input is closed.
const GRACE: Duration = Duration::from_secs(1);
const MAXIMUM_LINE_BYTES: usize = 240;

#[async_trait]
pub trait AndroidCommandPipe: Send + Sync {
    /// Why nothing written now arrives: what the command printed, or that it ended. `None` while it
    /// reads.
    fn ending(&self) -> Option<String>;
    /// Hands `text` over in order; fails when the command no longer reads.
    fn write(&self, text: &str) -> TrailResult<()>;
    /// Returns once the process is gone.
    async fn close(&self);
}

pub trait AndroidCommandPipeOpening: Send + Sync {
    /// Needs a Tokio runtime.
    fn open(&self, command: AndroidCommand) -> Arc<dyn AndroidCommandPipe>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidSubprocessPipeOpener;

impl AndroidCommandPipeOpening for AndroidSubprocessPipeOpener {
    fn open(&self, command: AndroidCommand) -> Arc<dyn AndroidCommandPipe> {
        Arc::new(SubprocessPipe::open(command))
    }
}

/// The first reason wins.
#[derive(Clone, Default)]
struct Ending(Arc<Mutex<Option<String>>>);

impl Ending {
    fn get(&self) -> Option<String> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    fn set(&self, reason: impl Into<String>) {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).get_or_insert_with(|| reason.into());
    }
}

/// For commands that say nothing while they work: anything printed is a failure and ends the pipe.
/// Dropping it closes the command's input.
struct SubprocessPipe {
    ending: Ending,
    input: Mutex<Option<mpsc::UnboundedSender<String>>>,
    gone: Shared<BoxFuture<'static, ()>>,
}

impl SubprocessPipe {
    fn open(command: AndroidCommand) -> Self {
        let (input, texts) = mpsc::unbounded_channel();
        let ending = Ending::default();
        let task = tokio::spawn(run(command, texts, ending.clone()));
        let ended = ending.clone();
        let gone = async move {
            if let Err(error) = task.await {
                LOG.debug("Android command pipe task failed", &[("error", LogValue::private(error))]);
            }
            ended.set("ended");
        };
        Self { ending, input: Mutex::new(Some(input)), gone: gone.boxed().shared() }
    }
}

#[async_trait]
impl AndroidCommandPipe for SubprocessPipe {
    fn ending(&self) -> Option<String> {
        self.ending.get()
    }

    fn write(&self, text: &str) -> TrailResult<()> {
        let input = self.input.lock().unwrap_or_else(PoisonError::into_inner);
        let sent =
            self.ending.get().is_none() && input.as_ref().is_some_and(|input| input.send(text.to_owned()).is_ok());
        if sent {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android command no longer reads its input.")
            .retryable(true))
    }

    async fn close(&self) {
        self.ending.set("closed");
        self.input.lock().unwrap_or_else(PoisonError::into_inner).take();
        self.gone.clone().await;
    }
}

async fn run(command: AndroidCommand, mut texts: mpsc::UnboundedReceiver<String>, ending: Ending) {
    let failed = |error: std::io::Error| {
        LOG.debug("Android command pipe failed", &[("error", LogValue::private(error))]);
    };
    let mut environment = mdns_overrides();
    environment.extend(command.environment.clone());
    SpawnLedger::shared().record_start(&command.executable.to_string_lossy(), &command.arguments);
    let spawned = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(environment)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(error) => {
            failed(error);
            ending.set("ended");
            return;
        }
    };
    if let (Some(mut input), Some(output), Some(errors)) =
        (child.stdin.take(), child.stdout.take(), child.stderr.take())
    {
        let (output, errors) = (first_line(output), first_line(errors));
        tokio::pin!(output, errors);
        loop {
            tokio::select! {
                text = texts.recv() => {
                    let Some(text) = text else { break };
                    if let Err(error) = input.write_all(text.as_bytes()).await {
                        failed(error);
                        break;
                    }
                }
                line = &mut output => {
                    ending.set(line);
                    break;
                }
                line = &mut errors => {
                    ending.set(line);
                    break;
                }
            }
        }
    }
    // The input went away with the block above: the command sees its end and leaves by itself.
    ending.set("ended");
    match tokio::time::timeout(GRACE, child.wait()).await {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => failed(error),
        Err(_) => {
            if let Err(error) = child.kill().await {
                failed(error);
            }
        }
    }
}

/// The first line printed, or that the command closed its output.
async fn first_line(mut source: impl AsyncRead + Unpin) -> String {
    let mut line = Vec::new();
    let mut chunk = [0_u8; MAXIMUM_LINE_BYTES];
    loop {
        match source.read(&mut chunk).await {
            Ok(0) => break,
            Ok(count) => {
                line.extend_from_slice(&chunk[..count]);
                if line.ends_with(b"\n") || line.len() >= MAXIMUM_LINE_BYTES {
                    break;
                }
            }
            Err(error) => {
                LOG.debug("Android command pipe output unreadable", &[("error", LogValue::private(error))]);
                break;
            }
        }
    }
    let text = String::from_utf8_lossy(&line).trim().to_owned();
    if text.is_empty() { "ended".to_owned() } else { text }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn shell(script: &str) -> Arc<dyn AndroidCommandPipe> {
        AndroidSubprocessPipeOpener.open(AndroidCommand::new("/bin/sh", ["-c", script]))
    }

    #[tokio::test]
    async fn what_the_command_prints_ends_the_pipe() {
        let pipe = shell("read line; echo \"refused $line\"; cat >/dev/null");
        assert_eq!(pipe.ending(), None);
        pipe.write("one\n").unwrap();
        while pipe.ending().is_none() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(pipe.ending().as_deref(), Some("refused one"));
        assert_eq!(pipe.write("two\n").unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
        pipe.close().await;
    }

    #[tokio::test]
    async fn closing_ends_the_command_and_keeps_what_was_written() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("input");
        let pipe = shell(&format!("cat > '{}'", file.display()));
        pipe.write("one\n").unwrap();
        pipe.write("two\n").unwrap();
        pipe.close().await;
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "one\ntwo\n");
        assert_eq!(pipe.ending().as_deref(), Some("closed"));
    }
}
