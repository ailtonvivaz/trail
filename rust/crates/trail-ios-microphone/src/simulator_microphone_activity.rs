//! Follows the selected app even when it first opens audio after the selection. Core Audio reports
//! the running state of the stream, independently of its contents.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::{LOG, native};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MicrophoneSignal {
    Processes,
    DefaultInput,
    Running(u32),
    RunningInput(u32),
    InputDevices(u32),
}

impl MicrophoneSignal {
    fn activity(process: u32) -> [Self; 3] {
        [Self::Running(process), Self::RunningInput(process), Self::InputDevices(process)]
    }
}

/// A read of Core Audio the delayed verification runs.
pub struct MicrophoneVerification {
    pub cancelled: Arc<AtomicBool>,
    pub work: Box<dyn FnOnce() + Send>,
}

impl MicrophoneVerification {
    pub fn perform(self) {
        if !self.cancelled.load(Ordering::SeqCst) {
            (self.work)();
        }
    }
}

pub type MicrophoneSignalHandler = Arc<dyn Fn() + Send + Sync>;
pub type MicrophoneListenerCancel = Box<dyn FnOnce() + Send>;

/// What the activity reads from Core Audio. Errors are Core Audio status codes.
pub trait MicrophoneSignalSource: Send + Sync {
    /// The application each audio process of the simulator runs.
    fn applications(&self, native_identifier: &str) -> Result<HashMap<u32, String>, i32>;
    fn default_input(&self) -> Result<Option<u32>, i32>;
    fn is_running_input(&self, process: u32) -> Result<bool, i32>;
    fn input_devices(&self, process: u32) -> Result<Vec<u32>, i32>;
    /// Runs `body` where signals are delivered, one at a time with them.
    fn serialize(&self, body: &mut dyn FnMut());
    fn schedule_verification(&self, verification: MicrophoneVerification, delay: Duration);
    /// `changed` is called inside [`serialize`](Self::serialize)'s exclusion.
    fn listen(
        &self,
        signal: MicrophoneSignal,
        changed: MicrophoneSignalHandler,
    ) -> Result<MicrophoneListenerCancel, i32>;
}

/// The Mac input the app must read for its recording to count.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MicrophoneActivityInput {
    /// The Mac's default input, the simulator's host route.
    SystemDefault,
    /// One device, such as Trail Microphone.
    Device(u32),
}

pub type MicrophoneActivityHandler = Arc<dyn Fn(bool) + Send + Sync>;

/// When to read the input bit again after the last signal of a burst. Core Audio sets it up to
/// about half a second after the IO notifications and sends no notification of its own, so one
/// read is not enough; the reads stop at the end of the list.
pub const MICROPHONE_VERIFICATION_DELAYS: [Duration; 4] =
    [Duration::from_millis(300), Duration::from_millis(800), Duration::from_millis(1_500), Duration::from_secs(3)];

#[derive(Default)]
struct Observed {
    listeners: HashMap<MicrophoneSignal, MicrophoneListenerCancel>,
    processes: HashSet<u32>,
    active: Option<HashSet<u32>>,
    verification: Option<Arc<AtomicBool>>,
}

struct Shared {
    native_identifier: String,
    application_id: String,
    input: MicrophoneActivityInput,
    source: Arc<dyn MicrophoneSignalSource>,
    on_change: MicrophoneActivityHandler,
    observed: Mutex<Observed>,
}

/// Observes until dropped or closed. `on_change` may close it.
pub struct SimulatorMicrophoneActivity(Arc<Shared>);

impl SimulatorMicrophoneActivity {
    pub fn new(
        native_identifier: &str,
        application_id: &str,
        input: MicrophoneActivityInput,
        on_change: MicrophoneActivityHandler,
    ) -> TrailResult<Self> {
        let source = Arc::new(native::HardwareSignals::new());
        Self::with_source(native_identifier, application_id, input, source, on_change)
    }

    pub fn with_source(
        native_identifier: &str,
        application_id: &str,
        input: MicrophoneActivityInput,
        source: Arc<dyn MicrophoneSignalSource>,
        on_change: MicrophoneActivityHandler,
    ) -> TrailResult<Self> {
        let shared = Arc::new(Shared {
            native_identifier: native_identifier.to_owned(),
            application_id: application_id.to_owned(),
            input,
            source: source.clone(),
            on_change,
            observed: Mutex::default(),
        });
        let mut started = Ok(());
        source.serialize(&mut || {
            started = shared
                .listen(MicrophoneSignal::Processes)
                .and_then(|()| shared.listen(MicrophoneSignal::DefaultInput))
                .and_then(|()| shared.refresh(Some(MicrophoneSignal::Processes), 0));
            if started.is_err() {
                shared.remove_listeners();
            }
        });
        match started {
            Ok(()) => Ok(Self(shared)),
            Err(status) => {
                LOG.debug("Could not observe simulator microphone activity", &[("status", LogValue::public(status))]);
                Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Could not prepare the simulator microphone.",
                ))
            }
        }
    }

    pub fn close(&self) {
        self.0.source.serialize(&mut || self.0.remove_listeners());
    }

    /// The simulator, container and app must all belong to the executable path. Liveness alone
    /// cannot establish which simulator owns a PID.
    pub fn owns_executable(path: Option<&str>, native_identifier: &str) -> bool {
        let marker = format!("/CoreSimulator/Devices/{native_identifier}/data/Containers/Bundle/Application/");
        let Some((_, rest)) = path.and_then(|path| path.rsplit_once(&marker)) else { return false };
        let suffix: Vec<&str> = rest.split('/').filter(|part| !part.is_empty()).collect();
        suffix.len() == 3 && suffix[1].ends_with(".app")
    }
}

impl Drop for SimulatorMicrophoneActivity {
    fn drop(&mut self) {
        self.close();
    }
}

impl Shared {
    fn observed(&self) -> MutexGuard<'_, Observed> {
        self.observed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn remove_listeners(&self) {
        let listeners: Vec<_> = {
            let mut observed = self.observed();
            cancel_verification(&mut observed);
            observed.listeners.drain().collect()
        };
        for (_, cancel) in listeners {
            cancel();
        }
    }

    fn remove_listener(&self, signal: MicrophoneSignal) {
        let cancel = self.observed().listeners.remove(&signal);
        if let Some(cancel) = cancel {
            cancel();
        }
    }

    fn listen(self: &Arc<Self>, signal: MicrophoneSignal) -> Result<(), i32> {
        if self.observed().listeners.contains_key(&signal) {
            return Ok(());
        }
        let shared: Weak<Self> = Arc::downgrade(self);
        let cancel = self.source.listen(
            signal,
            Arc::new(move || {
                if let Some(shared) = shared.upgrade()
                    && shared.observed().listeners.contains_key(&signal)
                {
                    shared.changed(Some(signal), 0);
                }
            }),
        )?;
        self.observed().listeners.insert(signal, cancel);
        Ok(())
    }

    fn changed(self: &Arc<Self>, signal: Option<MicrophoneSignal>, attempt: usize) {
        if let Err(status) = self.refresh(signal, attempt) {
            // A process can exit between the notification and the property read.
            LOG.debug("Could not refresh simulator microphone activity", &[("status", LogValue::public(status))]);
            self.publish(HashSet::new());
        }
    }

    fn follow_processes(self: &Arc<Self>) -> Result<bool, i32> {
        let applications = self.source.applications(&self.native_identifier)?;
        let current: HashSet<u32> = applications
            .iter()
            .filter(|(_, application)| **application == self.application_id)
            .map(|(process, _)| *process)
            .collect();
        let (added, removed) = {
            let mut observed = self.observed();
            let added: Vec<u32> = current.difference(&observed.processes).copied().collect();
            let removed: Vec<u32> = observed.processes.difference(&current).copied().collect();
            if current != observed.processes {
                cancel_verification(&mut observed);
            }
            observed.processes.retain(|process| current.contains(process));
            (added, removed)
        };
        for process in removed {
            MicrophoneSignal::activity(process).into_iter().for_each(|signal| self.remove_listener(signal));
        }
        for &process in &added {
            let signals = MicrophoneSignal::activity(process);
            if let Err(status) = signals.into_iter().try_for_each(|signal| self.listen(signal)) {
                signals.into_iter().for_each(|signal| self.remove_listener(signal));
                return Err(status);
            }
            self.observed().processes.insert(process);
        }
        Ok(!added.is_empty())
    }

    /// `signal` is none for a verification; `attempt` counts the verifications since the last
    /// signal.
    fn refresh(self: &Arc<Self>, signal: Option<MicrophoneSignal>, attempt: usize) -> Result<(), i32> {
        let verify = match signal {
            Some(MicrophoneSignal::Processes) => self.follow_processes()?,
            Some(_) => true,
            None => attempt < MICROPHONE_VERIFICATION_DELAYS.len(),
        };
        let processes: Vec<u32> = self.observed().processes.iter().copied().collect();
        let mut running = HashSet::new();
        if !processes.is_empty()
            && let Some(input) = self.expected_input()?.filter(|input| *input != native::UNKNOWN_OBJECT)
        {
            // The running bit covers the entire process, so multiple inputs are ambiguous.
            for &process in &processes {
                if self.source.is_running_input(process)? && self.source.input_devices(process)? == [input] {
                    running.insert(process);
                }
            }
        }
        if !running.is_empty() || processes.is_empty() {
            cancel_verification(&mut self.observed());
        } else if verify {
            // The IO/device notifications can precede the input bit settling, and the bit itself
            // sends no notification. Read it again a few times after the last signal in the burst.
            self.schedule_verification(attempt);
        }
        self.publish(running);
        Ok(())
    }

    fn schedule_verification(self: &Arc<Self>, attempt: usize) {
        let cancelled = Arc::new(AtomicBool::new(false));
        {
            let mut observed = self.observed();
            cancel_verification(&mut observed);
            observed.verification = Some(cancelled.clone());
        }
        let shared = Arc::downgrade(self);
        let token = cancelled.clone();
        let work = Box::new(move || {
            let Some(shared) = shared.upgrade() else { return };
            {
                let mut observed = shared.observed();
                if !observed.verification.as_ref().is_some_and(|current| Arc::ptr_eq(current, &token)) {
                    return;
                }
                observed.verification = None;
            }
            shared.changed(None, attempt + 1);
        });
        self.source
            .schedule_verification(MicrophoneVerification { cancelled, work }, MICROPHONE_VERIFICATION_DELAYS[attempt]);
    }

    fn expected_input(&self) -> Result<Option<u32>, i32> {
        match self.input {
            MicrophoneActivityInput::SystemDefault => self.source.default_input(),
            MicrophoneActivityInput::Device(device) => Ok(Some(device)),
        }
    }

    fn publish(&self, running: HashSet<u32>) {
        let previous = self.observed().active.replace(running.clone());
        if let Some(previous) = previous
            && previous.is_empty() == running.is_empty()
        {
            // A single process-list notification can contain both exit and relaunch.
            if running.is_empty() || !previous.is_disjoint(&running) {
                return;
            }
            (self.on_change)(false);
            if self.observed().listeners.is_empty() {
                return;
            }
        }
        (self.on_change)(!running.is_empty());
    }
}

fn cancel_verification(observed: &mut Observed) {
    if let Some(cancelled) = observed.verification.take() {
        cancelled.store(true, Ordering::SeqCst);
    }
}
