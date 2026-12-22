//! What VoiceOver says on the iOS Simulator, read from the log of its `vot` process: `simctl spawn
//! <udid> log stream --level debug --style ndjson --predicate 'process == "vot"'`, the same lines
//! the physical iPhone's `vot` logs, fed to the shared [`VoiceOverLogJournal`].

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use chrono::DateTime;
use tokio::sync::oneshot;
use trail_base::{OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_ios_shared::{VoiceOverLogEntry, VoiceOverLogJournal};
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::{Area, LogValue, Logger};

use crate::log_stream::{IosSimulatorLogStream, IosSimulatorLogStreamLauncher, IosSimulatorLogStreamLaunching};

static LOG: Logger = Logger::new(Area::Ios, "simulator-voiceover-log");

/// One line of `log stream --style ndjson` decoded into what the journal reads. A line that is not
/// a JSON object with an `eventMessage` (the header `log stream` prints first, a stray byte) is not
/// an entry.
#[derive(Debug, Default)]
pub struct IosSimulatorVoiceOverLogDecoder {
    last_time: Option<SystemTime>,
}

impl IosSimulatorVoiceOverLogDecoder {
    pub fn decode(&mut self, line: &str) -> Option<VoiceOverLogEntry> {
        if !line.starts_with('{') {
            return None;
        }
        let object: serde_json::Map<String, serde_json::Value> = match serde_json::from_str(line) {
            Ok(object) => object,
            Err(error) => {
                LOG.debug("VoiceOver log line is not JSON", &[("error", LogValue::error(&error))]);
                return None;
            }
        };
        let message = object.get("eventMessage")?.as_str()?;
        // A timestamp this decoder cannot read keeps the line, timed like the line before it: the
        // journal pairs lines by their log times, and the host's clock would put it hundreds of ms
        // off.
        let stamp = object.get("timestamp").and_then(serde_json::Value::as_str);
        // `2026-12-08 10:15:22.123456-0300`, the ndjson `timestamp`.
        let parsed = stamp.and_then(|stamp| DateTime::parse_from_str(stamp, "%Y-%m-%d %H:%M:%S%.f%z").ok());
        let time = match parsed {
            Some(parsed) => {
                let parsed = SystemTime::from(parsed);
                self.last_time = Some(parsed);
                parsed
            }
            None => {
                LOG.debug(
                    "VoiceOver log line time unreadable",
                    &[("timestamp", LogValue::private(stamp.unwrap_or_default()))],
                );
                self.last_time.unwrap_or_else(SystemTime::now)
            }
        };
        Some(VoiceOverLogEntry::new(message, time))
    }
}

struct Running {
    token: u64,
    stop: Arc<dyn Fn() + Send + Sync>,
    pump: Option<OwnedTask<()>>,
}

#[derive(Default)]
struct State {
    running: Option<Running>,
    generation: u64,
    closed: bool,
}

struct Inner {
    device_udid: String,
    xcrun_path: String,
    launcher: Arc<dyn IosSimulatorLogStreamLaunching>,
    /// How long `start` waits for `log stream` to print its header (it does in well under a
    /// second).
    ready_wait: Duration,
    /// Held while a process is being opened, so one open runs at a time.
    opening: tokio::sync::Mutex<()>,
    state: Mutex<State>,
}

/// One per Session (owned by [`IosSimulatorVoiceOver`](crate::IosSimulatorVoiceOver)), closed with
/// it. Opened lazily by `start` (call it only with VoiceOver on) and again by the next `start` when
/// the process exited. The stream pushes: nothing polls, and no signal is made up.
pub struct IosSimulatorVoiceOverLogReader {
    /// What the log said; its marks survive a reopen of the process.
    journal: VoiceOverLogJournal,
    inner: Arc<Inner>,
}

impl IosSimulatorVoiceOverLogReader {
    /// The `log stream` arguments after `simctl spawn <udid>`.
    pub const LOG_ARGUMENTS: [&'static str; 8] =
        ["log", "stream", "--level", "debug", "--style", "ndjson", "--predicate", "process == \"vot\""];

    pub fn new(device_udid: impl Into<String>, xcrun_path: impl Into<String>) -> Self {
        Self::with_launcher(device_udid, xcrun_path, Arc::new(IosSimulatorLogStreamLauncher), Duration::from_secs(3))
    }

    pub fn with_launcher(
        device_udid: impl Into<String>,
        xcrun_path: impl Into<String>,
        launcher: Arc<dyn IosSimulatorLogStreamLaunching>,
        ready_wait: Duration,
    ) -> Self {
        let device_udid = device_udid.into();
        Self {
            journal: VoiceOverLogJournal::new(device_udid.clone()),
            inner: Arc::new(Inner {
                device_udid,
                xcrun_path: xcrun_path.into(),
                launcher,
                ready_wait,
                opening: tokio::sync::Mutex::new(()),
                state: Mutex::default(),
            }),
        }
    }

    pub fn journal(&self) -> &VoiceOverLogJournal {
        &self.journal
    }

    /// Makes sure the log process runs (idempotent; joins an open in progress). Fails when the
    /// reader is closed or its format is unknown.
    pub async fn start(&self) -> TrailResult<()> {
        if self.journal.is_format_unknown() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The simulator's VoiceOver log format is not one this version reads.",
            ));
        }
        let _opening = self.inner.opening.lock().await;
        let ready = {
            let mut state = lock(&self.inner.state);
            if state.closed {
                return Err(TrailError::new(
                    TrailErrorCode::SessionStale,
                    "The iOS Simulator VoiceOver log reader was closed.",
                ));
            }
            if state.running.is_some() {
                return Ok(());
            }
            let mut arguments = vec!["simctl", "spawn", self.inner.device_udid.as_str()];
            arguments.extend(Self::LOG_ARGUMENTS);
            let started = self.inner.launcher.launch(SimulatorCommand::new(self.inner.xcrun_path.clone(), arguments));
            state.generation += 1;
            let token = state.generation;
            let stop = started.stopper();
            let (ready_sender, ready) = oneshot::channel();
            let task =
                OwnedTask::spawn(pump(Arc::downgrade(&self.inner), self.journal.clone(), started, token, ready_sender));
            state.running = Some(Running { token, stop, pump: Some(task) });
            ready
        };
        // `log stream` prints its header once it streams: until then what VoiceOver says is lost,
        // and the first command's receipt would be empty. Waits for it, bounded.
        let streaming = matches!(tokio::time::timeout(self.inner.ready_wait, ready).await, Ok(Ok(())));
        LOG.debug(
            "VoiceOver log stream started",
            &[
                ("device", LogValue::id(&self.inner.device_udid)),
                ("streaming", LogValue::public(if streaming { "yes" } else { "no" })),
            ],
        );
        Ok(())
    }

    /// Ends the process and every `changes()` stream of the journal; the Session is going away.
    pub async fn close(&self) {
        let running = {
            let mut state = lock(&self.inner.state);
            state.closed = true;
            state.running.take()
        };
        let stop = running.map(|running| {
            drop(running.pump);
            running.stop
        });
        self.journal.finish();
        if let Some(stop) = stop {
            stop();
        }
    }
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Inner {
    /// Whether the process `token` is still the reader's.
    fn is_current(&self, token: u64) -> bool {
        let state = lock(&self.state);
        !state.closed && state.generation == token
    }

    /// Forgets the process `token`, when it is still the reader's.
    fn release(&self, token: u64) {
        let running = {
            let mut state = lock(&self.state);
            state.running.take_if(|running| running.token == token)
        };
        // Its pump is the caller, which ends right after.
        drop(running);
    }
}

async fn pump(
    inner: Weak<Inner>,
    journal: VoiceOverLogJournal,
    mut running: IosSimulatorLogStream,
    token: u64,
    ready: oneshot::Sender<()>,
) {
    let mut decoder = IosSimulatorVoiceOverLogDecoder::default();
    let mut ready = Some(ready);
    let failure = loop {
        let line = match running.lines.next().await {
            Ok(Some(line)) => line,
            Ok(None) => break None,
            Err(error) => break Some(error),
        };
        if let Some(ready) = ready.take() {
            // Nobody waits any more.
            let _ = ready.send(());
        }
        let Some(reader) = inner.upgrade() else { return };
        if !reader.is_current(token) {
            return;
        }
        let Some(entry) = decoder.decode(&line) else { continue };
        journal.ingest(&[entry]);
        if journal.is_format_unknown() {
            LOG.debug(
                "VoiceOver log format unknown on the simulator; the log stream is closed",
                &[("device", LogValue::id(&reader.device_udid))],
            );
            running.stop();
            reader.release(token);
            return;
        }
    };
    let Some(reader) = inner.upgrade() else { return };
    if let Some(error) = failure {
        LOG.debug(
            "VoiceOver log stream failed",
            &[("device", LogValue::id(&reader.device_udid)), ("error", LogValue::error(&error))],
        );
    }
    if !reader.is_current(token) {
        return;
    }
    LOG.debug(
        "VoiceOver log stream ended; the next start reopens it",
        &[("device", LogValue::id(&reader.device_udid))],
    );
    reader.release(token);
    running.stop();
    journal.source_ended();
}
