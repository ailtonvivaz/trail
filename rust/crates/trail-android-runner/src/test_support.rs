//! A scripted socket, forward controller and command runner for the channel's tests.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_runtime::SessionTeardownReport;

use crate::error::RunnerResult;
use crate::forward::{AndroidRunnerForwardControlling, AndroidRunnerForwardLease};
use crate::socket::{AndroidRunnerSocket, AndroidRunnerSocketConnecting};
use crate::transport::{AndroidRunnerTransport, AndroidRunnerTransportError};

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn lease() -> AndroidRunnerForwardLease {
    AndroidRunnerForwardLease { serial: "emulator-5554".into(), local_port: 43127, guest_port: 38181 }
}

/// Answers each written frame with the inbound chunks it returns.
#[async_trait]
pub(crate) trait Peer: Send + Sync {
    async fn respond(&self, frame: &[u8]) -> Vec<Vec<u8>>;
}

#[derive(Default)]
pub(crate) struct ScriptedSocket {
    inbound: Mutex<VecDeque<u8>>,
    changed: Notify,
    closed: AtomicBool,
    peer: Option<Arc<dyn Peer>>,
    writes: Mutex<Vec<Vec<u8>>>,
    read_maximums: Mutex<Vec<usize>>,
    close_count: AtomicUsize,
}

impl ScriptedSocket {
    pub(crate) fn new(chunks: Vec<Vec<u8>>, peer: Option<Arc<dyn Peer>>) -> Arc<Self> {
        Arc::new(Self { inbound: Mutex::new(chunks.into_iter().flatten().collect()), peer, ..Self::default() })
    }

    pub(crate) fn writes(&self) -> Vec<Vec<u8>> {
        lock(&self.writes).clone()
    }

    pub(crate) fn read_maximums(&self) -> Vec<usize> {
        lock(&self.read_maximums).clone()
    }

    pub(crate) fn close_count(&self) -> usize {
        self.close_count.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidRunnerSocket for ScriptedSocket {
    async fn read(&self, maximum_bytes: usize) -> Result<Vec<u8>, AndroidRunnerTransportError> {
        lock(&self.read_maximums).push(maximum_bytes);
        loop {
            let changed = self.changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            {
                let mut inbound = lock(&self.inbound);
                if !inbound.is_empty() {
                    let count = maximum_bytes.min(inbound.len());
                    return Ok(inbound.drain(..count).collect());
                }
            }
            if self.closed.load(Ordering::SeqCst) {
                return Ok(Vec::new());
            }
            changed.await;
        }
    }

    async fn write(&self, data: &[u8]) -> Result<(), AndroidRunnerTransportError> {
        if self.closed.load(Ordering::SeqCst) {
            return Err(AndroidRunnerTransportError::ConnectionClosed);
        }
        lock(&self.writes).push(data.to_vec());
        if let Some(peer) = &self.peer {
            for response in peer.respond(data).await {
                lock(&self.inbound).extend(response);
                self.changed.notify_waiters();
            }
        }
        Ok(())
    }

    async fn close(&self) -> Result<(), AndroidRunnerTransportError> {
        if !self.closed.swap(true, Ordering::SeqCst) {
            self.close_count.fetch_add(1, Ordering::SeqCst);
            self.changed.notify_waiters();
        }
        Ok(())
    }
}

#[derive(Default)]
pub(crate) struct RecordingForward {
    open_count: AtomicUsize,
    close_count: AtomicUsize,
}

impl RecordingForward {
    pub(crate) fn open_count(&self) -> usize {
        self.open_count.load(Ordering::SeqCst)
    }

    pub(crate) fn close_count(&self) -> usize {
        self.close_count.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl AndroidRunnerForwardControlling for RecordingForward {
    async fn open(&self, serial: &str, guest_port: u16, _timeout: Duration) -> RunnerResult<AndroidRunnerForwardLease> {
        self.open_count.fetch_add(1, Ordering::SeqCst);
        Ok(AndroidRunnerForwardLease { serial: serial.to_owned(), local_port: 43127, guest_port })
    }

    async fn close(&self, _lease: &AndroidRunnerForwardLease, _timeout: Duration) -> SessionTeardownReport {
        self.close_count.fetch_add(1, Ordering::SeqCst);
        SessionTeardownReport::new(true, Vec::new())
    }
}

pub(crate) struct FailingConnector;

#[async_trait]
impl AndroidRunnerSocketConnecting for FailingConnector {
    async fn connect(
        &self,
        _host: &str,
        _port: u16,
    ) -> Result<Arc<dyn AndroidRunnerSocket>, AndroidRunnerTransportError> {
        Err(AndroidRunnerTransportError::ConnectionFailed)
    }
}

pub(crate) fn transport(socket: Arc<ScriptedSocket>, forward: Arc<RecordingForward>) -> AndroidRunnerTransport {
    AndroidRunnerTransport::new(socket, forward, lease(), Duration::from_secs(1))
}

pub(crate) fn command_result(exit: i32, standard_output: &str, standard_error: &str) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(exit),
        standard_output: standard_output.into(),
        standard_error: standard_error.into(),
    }
}

/// Replays results in order and records the commands.
pub(crate) struct RecordingRunner {
    results: Mutex<VecDeque<CommandResult>>,
    commands: Mutex<Vec<AndroidCommand>>,
}

impl RecordingRunner {
    pub(crate) fn new(results: Vec<CommandResult>) -> Arc<Self> {
        Arc::new(Self { results: Mutex::new(results.into()), commands: Mutex::default() })
    }

    pub(crate) fn commands(&self) -> Vec<AndroidCommand> {
        lock(&self.commands).clone()
    }
}

impl CommandRunner for RecordingRunner {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let result = lock(&self.results).pop_front().ok_or_else(|| {
            CommandError::new(CommandErrorKind::SubprocessFailed, &command, Some("No fake result remains.".into()))
        });
        lock(&self.commands).push(command);
        result
    }
}
