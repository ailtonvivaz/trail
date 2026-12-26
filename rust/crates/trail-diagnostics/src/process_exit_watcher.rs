//! Tells when any of a set of host processes exits. A signal means "read again"; the observation
//! drops an unchanged reading.
//!
//! The watched set is replaced as a whole: a reader that has just looked at the world hands over
//! the pids it found (`watch`), pids no longer in it are dropped, new ones are armed. A pid that
//! is already gone when it is handed over signals at once, because the reading that found it is
//! stale. The processes are checked by the identity `trail-host` reads, on a short interval and
//! only while some are watched.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use trail_base::{ChangeSignal, EventStream, OwnedTask, SharedClock};
use trail_host::identity::{IdentityEvidence, evidence, process_start_identity};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Tools, "process-exit");

/// How often the watched processes are checked.
pub const PROCESS_EXIT_CHECK_INTERVAL: Duration = Duration::from_millis(50);

pub trait ProcessExitWatching: Send + Sync {
    /// Yields after each exit of a watched process. Many consumers may listen at once.
    fn changes(&self) -> EventStream<()>;
    /// The pids being watched now.
    fn watched_process_ids(&self) -> HashSet<i32>;
    /// Makes `pids` the watched set.
    fn watch(&self, pids: &HashSet<i32>);
}

/// A process as it was when it was armed.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Watched {
    identity: Option<String>,
}

impl Watched {
    /// Whether the process of `pid` is no longer the one that was armed. A process whose identity
    /// could be read and now cannot has exited, even before its parent collects it.
    fn has_exited(&self, pid: u32) -> bool {
        match &self.identity {
            Some(identity) => process_start_identity(pid).as_ref() != Some(identity),
            // Alive but never identifiable (another user's process).
            None => evidence(pid, "") == IdentityEvidence::MismatchProven,
        }
    }
}

#[derive(Default)]
struct State {
    watched: HashMap<i32, Watched>,
    checking: bool,
}

struct Shared {
    label: String,
    signal: ChangeSignal<()>,
    state: Mutex<State>,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Drops the processes that exited and says so. False once none is left to check.
    fn check(&self) -> bool {
        let (exited, remaining) = {
            let mut state = self.lock();
            let exited: Vec<i32> = state
                .watched
                .iter()
                .filter(|(pid, watched)| u32::try_from(**pid).is_ok_and(|pid| watched.has_exited(pid)))
                .map(|(pid, _)| *pid)
                .collect();
            for pid in &exited {
                state.watched.remove(pid);
            }
            state.checking = !state.watched.is_empty();
            (exited, state.checking)
        };
        for pid in &exited {
            LOG.debug(
                "Watched process exited",
                &[("watcher", LogValue::private(&self.label)), ("pid", LogValue::public(*pid))],
            );
        }
        if !exited.is_empty() {
            self.signal.notify_all();
        }
        remaining
    }
}

pub struct ProcessExitWatcher {
    shared: Arc<Shared>,
    clock: SharedClock,
    checker: Mutex<Option<OwnedTask<()>>>,
}

impl ProcessExitWatcher {
    pub fn new(label: impl Into<String>, clock: SharedClock) -> Self {
        let shared = Shared { label: label.into(), signal: ChangeSignal::new(), state: Mutex::default() };
        Self { shared: Arc::new(shared), clock, checker: Mutex::new(None) }
    }

    fn start_checking(&self) {
        let shared = self.shared.clone();
        let clock = self.clock.clone();
        let task = OwnedTask::spawn(async move {
            loop {
                clock.sleep_for(PROCESS_EXIT_CHECK_INTERVAL).await;
                if !shared.check() {
                    break;
                }
            }
        });
        *self.checker.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(task);
    }
}

impl ProcessExitWatching for ProcessExitWatcher {
    fn changes(&self) -> EventStream<()> {
        self.shared.signal.changes(None)
    }

    fn watched_process_ids(&self) -> HashSet<i32> {
        self.shared.lock().watched.keys().copied().collect()
    }

    /// Call inside a Tokio runtime.
    fn watch(&self, pids: &HashSet<i32>) {
        let mut gone = false;
        let start = {
            let mut state = self.shared.lock();
            state.watched.retain(|pid, _| pids.contains(pid));
            for &pid in pids {
                let Ok(process) = u32::try_from(pid) else { continue };
                if process == 0 || state.watched.contains_key(&pid) {
                    continue;
                }
                let watched = Watched { identity: process_start_identity(process) };
                if watched.has_exited(process) {
                    gone = true;
                    continue;
                }
                state.watched.insert(pid, watched);
            }
            let start = !state.checking && !state.watched.is_empty();
            state.checking |= start;
            start
        };
        if start {
            self.start_checking();
        }
        if gone {
            LOG.debug("Watched process already gone", &[("watcher", LogValue::private(&self.shared.label))]);
            self.shared.signal.notify_all();
        }
    }
}
