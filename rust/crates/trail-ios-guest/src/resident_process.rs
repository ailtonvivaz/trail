//! The process of a resident guest tool: lines in, lines out.

use std::collections::HashMap;
use std::process::Stdio;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::Child;
use tokio::sync::{Notify, mpsc, watch};
use trail_base::{Buffering, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_ios_toolchain::{LOG, SimulatorCommand};
use trail_logging::LogValue;

use crate::line_splitter::LineSplitter;
use crate::native;

/// A line longer than this is cut (the tool's answers are small JSON objects).
const MAXIMUM_LINE_BYTES: usize = 1_024 * 1_024;
const STANDARD_ERROR_LIMIT_BYTES: usize = 4_096;
/// How long the tool has to end on its own once its input closed, before it is signalled.
const END_OF_INPUT_GRACE: Duration = Duration::from_millis(300);
const TERMINATE_GRACE: Duration = Duration::from_secs(1);

/// One running resident tool.
#[async_trait]
pub trait IosSimulatorResidentProcess: Send + Sync {
    /// Writes one line (the newline is added). Fails when the process is gone.
    async fn write(&self, line: &str) -> TrailResult<()>;
    /// The next answer line the tool printed (never an event line); `None` once it ended.
    async fn next_line(&self) -> TrailResult<Option<String>>;
    /// The event lines the tool prints from now on; the stream ends when the process ends.
    fn events(&self) -> EventStream<String>;
    /// Closes its input and ends it; returns once it is gone.
    async fn terminate(&self);
}

#[async_trait]
pub trait IosSimulatorResidentProcessLaunching: Send + Sync {
    async fn launch(&self, command: SimulatorCommand) -> TrailResult<Arc<dyn IosSimulatorResidentProcess>>;
}

/// `simctl spawn` as a child process, with pipes kept open for the life of the tool.
#[derive(Debug, Clone, Copy, Default)]
pub struct SubprocessResidentProcessLauncher;

#[async_trait]
impl IosSimulatorResidentProcessLaunching for SubprocessResidentProcessLauncher {
    async fn launch(&self, command: SimulatorCommand) -> TrailResult<Arc<dyn IosSimulatorResidentProcess>> {
        Ok(Arc::new(SubprocessResidentProcess::start(command)))
    }
}

type Line = TrailResult<String>;

struct SubprocessResidentProcess {
    /// `None` once no more input goes to the tool.
    input: Arc<Mutex<Option<mpsc::UnboundedSender<String>>>>,
    lines: tokio::sync::Mutex<mpsc::UnboundedReceiver<Line>>,
    events: Arc<ResidentEventLines>,
    kill: Arc<Notify>,
    /// Its sender is dropped when the process is gone.
    gone: watch::Receiver<()>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl SubprocessResidentProcess {
    fn start(command: SimulatorCommand) -> Self {
        let (input, outbound) = mpsc::unbounded_channel();
        let (inbound, lines) = mpsc::unbounded_channel();
        let (finished, gone) = watch::channel(());
        let input = Arc::new(Mutex::new(Some(input)));
        let events = Arc::new(ResidentEventLines::default());
        let kill = Arc::new(Notify::new());
        let run = Run { command, outbound, inbound, input: Arc::clone(&input), events: Arc::clone(&events) };
        let killed = Arc::clone(&kill);
        tokio::spawn(async move {
            run.follow(killed).await;
            drop(finished);
        });
        Self { input, lines: tokio::sync::Mutex::new(lines), events, kill, gone }
    }
}

/// A process nobody holds any more gets the end of its input, which ends the tool.
impl Drop for SubprocessResidentProcess {
    fn drop(&mut self) {
        lock(&self.input).take();
    }
}

struct Run {
    command: SimulatorCommand,
    outbound: mpsc::UnboundedReceiver<String>,
    inbound: mpsc::UnboundedSender<Line>,
    input: Arc<Mutex<Option<mpsc::UnboundedSender<String>>>>,
    events: Arc<ResidentEventLines>,
}

impl Run {
    async fn follow(self, kill: Arc<Notify>) {
        let Self { command, outbound, inbound, input, events } = self;
        let spawned = tokio::process::Command::new(&command.executable)
            .args(&command.arguments)
            .envs(&command.environment)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true)
            .spawn();
        let failure = match spawned {
            Ok(mut child) => {
                let ended = tokio::select! {
                    ended = converse(&mut child, outbound, &inbound, &input, &events) => Some(ended),
                    () = kill.notified() => None,
                };
                match ended {
                    Some(Ok(status)) => {
                        LOG.debug("Resident guest helper process ended", &[("status", LogValue::private(status))]);
                        None
                    }
                    Some(Err(error)) => Some(error),
                    None => {
                        tear_down(child).await;
                        None
                    }
                }
            }
            Err(error) => Some(error),
        };
        lock(&input).take();
        if let Some(error) = failure {
            LOG.debug("Resident guest helper process failed", &[("cause", LogValue::error(&error))]);
            // Nobody may be waiting any more.
            let _ = inbound.send(Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                format!("The resident guest helper process failed: {}.", error.kind()),
            )));
        }
        events.finish();
    }
}

async fn converse(
    child: &mut Child,
    mut outbound: mpsc::UnboundedReceiver<String>,
    inbound: &mpsc::UnboundedSender<Line>,
    input: &Mutex<Option<mpsc::UnboundedSender<String>>>,
    events: &ResidentEventLines,
) -> std::io::Result<std::process::ExitStatus> {
    let missing = || std::io::Error::other("the child is missing a pipe");
    let mut standard_input = child.stdin.take().ok_or_else(missing)?;
    let mut standard_output = child.stdout.take().ok_or_else(missing)?;
    let mut standard_error = child.stderr.take().ok_or_else(missing)?;
    let write = async move {
        while let Some(line) = outbound.recv().await {
            standard_input.write_all(format!("{line}\n").as_bytes()).await?;
            standard_input.flush().await?;
        }
        standard_input.shutdown().await
    };
    let read = async {
        let mut splitter = LineSplitter::new(MAXIMUM_LINE_BYTES);
        let mut buffer = vec![0; 64 * 1024];
        loop {
            let count = standard_output.read(&mut buffer).await?;
            if count == 0 {
                break;
            }
            splitter.push(&buffer[..count], |line| {
                if ResidentEventLines::is_event(&line) {
                    events.publish(&line);
                } else {
                    // The reader may be gone with its process.
                    let _ = inbound.send(Ok(line));
                }
            });
        }
        // Output ending means the tool ended: stop writing to it.
        lock(input).take();
        Ok::<_, std::io::Error>(())
    };
    // Drained so a chatty tool never blocks on a full pipe.
    let drain = async {
        let mut text = Vec::new();
        let mut buffer = vec![0; 4_096];
        loop {
            let count = standard_error.read(&mut buffer).await?;
            if count == 0 {
                break;
            }
            let room = STANDARD_ERROR_LIMIT_BYTES.saturating_sub(text.len()).min(count);
            text.extend_from_slice(&buffer[..room]);
        }
        if !text.is_empty() {
            LOG.debug("Resident guest helper stderr", &[("text", LogValue::private(String::from_utf8_lossy(&text)))]);
        }
        Ok::<_, std::io::Error>(())
    };
    tokio::try_join!(write, read, drain)?;
    child.wait().await
}

async fn tear_down(mut child: Child) {
    if let Some(pid) = child.id() {
        if let Err(error) = native::send_signal(pid, libc::SIGTERM) {
            LOG.debug("Could not signal the resident guest helper", &[("cause", LogValue::error(&error))]);
        }
        if tokio::time::timeout(TERMINATE_GRACE, child.wait()).await.is_ok() {
            return;
        }
    }
    if let Err(error) = child.kill().await {
        LOG.debug("Could not kill the resident guest helper", &[("cause", LogValue::error(&error))]);
    }
}

#[async_trait]
impl IosSimulatorResidentProcess for SubprocessResidentProcess {
    async fn write(&self, line: &str) -> TrailResult<()> {
        let sent = lock(&self.input).as_ref().is_some_and(|input| input.send(line.to_owned()).is_ok());
        if sent {
            Ok(())
        } else {
            Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "The resident guest helper is gone."))
        }
    }

    async fn next_line(&self) -> TrailResult<Option<String>> {
        self.lines.lock().await.recv().await.transpose()
    }

    fn events(&self) -> EventStream<String> {
        self.events.stream()
    }

    async fn terminate(&self) {
        lock(&self.input).take();
        let mut gone = self.gone.clone();
        // `changed` only ever fails: the sender is dropped, never written.
        if tokio::time::timeout(END_OF_INPUT_GRACE, gone.changed()).await.is_err() {
            self.kill.notify_one();
            let _ = gone.changed().await;
        }
    }
}

#[derive(Default)]
struct Listeners {
    senders: HashMap<u64, EventSender<String>>,
    next_id: u64,
    ended: bool,
}

/// The tool's unsolicited event lines, broadcast to every listener of one process.
#[derive(Default)]
pub struct ResidentEventLines {
    listeners: Arc<Mutex<Listeners>>,
}

impl ResidentEventLines {
    /// A JSON object with a string `event`: what the tool prints unasked. Answers never carry it.
    pub fn is_event(line: &str) -> bool {
        line.starts_with('{')
            && line.contains("\"event\"")
            && serde_json::from_str::<serde_json::Value>(line)
                .is_ok_and(|object| object.get("event").is_some_and(serde_json::Value::is_string))
    }

    pub fn stream(&self) -> EventStream<String> {
        let (sender, stream) = event_stream(Buffering::Newest(16));
        let id = {
            let mut listeners = lock(&self.listeners);
            if listeners.ended {
                None
            } else {
                listeners.next_id += 1;
                let id = listeners.next_id;
                listeners.senders.insert(id, sender.clone());
                Some(id)
            }
        };
        let Some(id) = id else {
            sender.finish();
            return stream;
        };
        let listeners = Arc::downgrade(&self.listeners);
        sender.on_termination(move |_| {
            if let Some(listeners) = listeners.upgrade() {
                let removed = lock(&listeners).senders.remove(&id);
                drop(removed);
            }
        });
        stream
    }

    pub fn publish(&self, line: &str) {
        let senders: Vec<_> = lock(&self.listeners).senders.values().cloned().collect();
        for sender in senders {
            sender.send(line.to_owned());
        }
    }

    pub fn finish(&self) {
        let senders: Vec<_> = {
            let mut listeners = lock(&self.listeners);
            listeners.ended = true;
            listeners.senders.drain().map(|(_, sender)| sender).collect()
        };
        for sender in senders {
            sender.finish();
        }
    }
}
