//! One source per device. Selecting a file or speech arms it until the app starts recording. A
//! choice made while another is still preparing replaces it: the newest choice wins.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use tokio::sync::{mpsc, watch};
use tokio_util::sync::CancellationToken;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::MicrophoneEvent;
use trail_session::DeviceSessionAccess;

use super::{MicrophoneProvider, MicrophoneProviderEvent, MicrophoneSelection, MicrophoneState};

static LOG: Logger = Logger::new(Area::Tools, "microphone");

/// Seconds since the Unix epoch.
pub type MicrophoneTimestamp = Arc<dyn Fn() -> f64 + Send + Sync>;

/// Told of each entry added to a device's history.
pub type MicrophoneEventListener = Box<dyn Fn(&DeviceId, &MicrophoneEvent) + Send + Sync>;

/// What is told of each entry of a device's history, and of what an app heard.
pub struct MicrophoneHooks {
    pub on_event: MicrophoneEventListener,
    /// A recording started to hear this file or speech.
    pub on_heard: Box<dyn Fn(&MicrophoneSelection) + Send + Sync>,
}

impl Default for MicrophoneHooks {
    fn default() -> Self {
        Self { on_event: Box::new(|_, _| {}), on_heard: Box::new(|_| {}) }
    }
}

#[derive(Debug, Clone, Copy)]
enum Capture {
    Active { since: u64 },
    Paused { elapsed: u64 },
}

impl Capture {
    fn injecting(self) -> bool {
        matches!(self, Self::Active { .. })
    }

    fn duration(self, now: u64) -> f64 {
        let nanoseconds = match self {
            Self::Active { since } => now.saturating_sub(since),
            Self::Paused { elapsed } => elapsed,
        };
        nanoseconds as f64 / 1_000_000_000.0
    }
}

struct Input {
    id: u64,
    selection: MicrophoneSelection,
    capture: Option<Capture>,
    level: Option<f64>,
    audio_duration: Option<f64>,
    _listener: Option<OwnedTask<()>>,
}

impl Input {
    fn new(id: u64, selection: MicrophoneSelection) -> Self {
        Self { id, selection, capture: None, level: None, audio_duration: None, _listener: None }
    }
}

#[derive(Clone)]
struct Preparation {
    id: u64,
    cancelled: CancellationToken,
    /// Its sender goes when the preparation ends.
    done: watch::Receiver<()>,
}

type StopOutcome = watch::Receiver<Option<TrailResult<()>>>;

#[derive(Default)]
struct State {
    inputs: HashMap<DeviceId, Input>,
    history: HashMap<DeviceId, Vec<MicrophoneEvent>>,
    observers: HashMap<DeviceId, Vec<EventSender<MicrophoneState>>>,
    preparing: HashMap<DeviceId, Preparation>,
    stopping: HashMap<DeviceId, StopOutcome>,
    following_inputs: Option<OwnedTask<()>>,
    next_id: u64,
    closed: bool,
}

impl State {
    fn id(&mut self) -> u64 {
        self.next_id += 1;
        self.next_id
    }
}

struct Inner {
    provider: Option<Arc<dyn MicrophoneProvider>>,
    clock: SharedClock,
    timestamp: MicrophoneTimestamp,
    hooks: MicrophoneHooks,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct MicrophoneController {
    inner: Arc<Inner>,
}

impl MicrophoneController {
    pub fn new(
        provider: Option<Arc<dyn MicrophoneProvider>>,
        clock: SharedClock,
        timestamp: MicrophoneTimestamp,
        hooks: MicrophoneHooks,
    ) -> Self {
        Self { inner: Arc::new(Inner { provider, clock, timestamp, hooks, state: Mutex::default() }) }
    }

    pub fn state(&self, device_id: &DeviceId) -> MicrophoneState {
        self.inner.snapshot(&self.inner.lock(), device_id)
    }

    /// Republishes every device's state on each change of the Mac's inputs.
    fn follow_host_inputs(&self, state: &mut State) {
        if state.following_inputs.is_some() {
            return;
        }
        let Some(mut changes) = self.inner.provider.as_ref().and_then(|provider| provider.host_input_changes()) else {
            return;
        };
        let inner = Arc::downgrade(&self.inner);
        state.following_inputs = Some(OwnedTask::spawn(async move {
            while changes.next().await.is_some() {
                let Some(inner) = inner.upgrade() else { return };
                if inner.lock().closed {
                    return;
                }
                inner.republish();
            }
        }));
    }

    pub fn changes(&self, device_id: &DeviceId) -> EventStream<MicrophoneState> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.inner.lock();
        sender.send(self.inner.snapshot(&state, device_id));
        if state.closed {
            sender.finish();
            return stream;
        }
        self.follow_host_inputs(&mut state);
        let observers = state.observers.entry(device_id.clone()).or_default();
        observers.retain(|observer| !observer.is_terminated());
        observers.push(sender);
        stream
    }

    /// Sends every observer the current state again: the sources a device offers changed outside a
    /// selection (Trail Microphone was installed or removed).
    pub fn republish(&self) {
        self.inner.republish();
    }

    pub async fn set(
        &self,
        selection: MicrophoneSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<MicrophoneState> {
        let cancelled = CancellationToken::new();
        // A caller that gives up cancels its choice; the work still runs to a consistent state.
        let guard = cancelled.clone().drop_guard();
        let (inner, access) = (self.inner.clone(), access.clone());
        let outcome = tokio::spawn(async move { inner.set(selection, access, cancelled).await }).await;
        guard.disarm();
        outcome.map_err(|_| TrailError::new(TrailErrorCode::Internal, "The microphone change did not finish."))?
    }

    pub async fn stop(&self, device_id: &DeviceId, ending_session: bool) {
        self.inner.stop_quietly(device_id, ending_session).await;
    }

    pub async fn shutdown(&self) {
        let devices: HashSet<DeviceId> = {
            let mut state = self.inner.lock();
            state.closed = true;
            state.following_inputs = None;
            state.inputs.keys().chain(state.preparing.keys()).chain(state.stopping.keys()).cloned().collect()
        };
        for device_id in devices {
            self.inner.stop_quietly(&device_id, true).await;
        }
        let observers = std::mem::take(&mut self.inner.lock().observers);
        for sender in observers.values().flatten() {
            sender.finish();
        }
    }
}

fn cancelled_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
}

fn replaced_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "A newer microphone choice replaced this one.")
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn sources(&self, device_id: &DeviceId) -> Vec<String> {
        self.provider.as_ref().map(|provider| provider.supported_sources(device_id)).unwrap_or_default()
    }

    fn permission_for(&self, device_id: &DeviceId) -> String {
        self.provider.as_ref().map_or_else(|| "unavailable".to_owned(), |p| p.permission_for(device_id))
    }

    fn snapshot(&self, state: &State, device_id: &DeviceId) -> MicrophoneState {
        let namespace = device_id.namespace();
        let physical = matches!(namespace, DeviceNamespace::IosDevice | DeviceNamespace::AndroidDevice);
        let sources = if physical { Vec::new() } else { self.sources(device_id) };
        let provider = self.provider.as_ref();
        let reason = if !sources.is_empty() {
            None
        } else if let Some(reason) =
            (!physical).then(|| provider.and_then(|p| p.unsupported_reason(device_id))).flatten()
        {
            Some(reason)
        } else {
            Some(
                match namespace {
                    DeviceNamespace::IosDevice | DeviceNamespace::AndroidDevice => "physicalDevice",
                    DeviceNamespace::AndroidEmulator => "androidCaptureUnavailable",
                    DeviceNamespace::IosSimulator
                    | DeviceNamespace::IosInstance
                    | DeviceNamespace::AndroidInstance
                    | DeviceNamespace::IosAppiumDevice
                    | DeviceNamespace::IosAppiumSimulator
                    | DeviceNamespace::AndroidAppiumDevice
                    | DeviceNamespace::AndroidAppiumEmulator => "unavailable",
                }
                .to_owned(),
            )
        };
        let input = state.inputs.get(device_id);
        let offers_host = sources.iter().any(|source| source == "host");
        MicrophoneState {
            device_id: device_id.as_str().to_owned(),
            unsupported_reason: reason,
            source: if sources.is_empty() {
                "unsupported".to_owned()
            } else {
                input.map_or_else(|| "off".to_owned(), |input| input.selection.source.clone())
            },
            application_id: input.and_then(|input| input.selection.application_id.clone()),
            completed_recordings: None,
            injecting: input.and_then(|input| input.capture).is_some_and(Capture::injecting),
            pending: input.is_some_and(|input| input.selection.source == "releasing"),
            permission: if sources.is_empty() { "unavailable".to_owned() } else { self.permission_for(device_id) },
            history: state.history.get(device_id).cloned().unwrap_or_default(),
            level: input.and_then(|input| input.level),
            selection: input.map(|input| input.selection.clone()).filter(|s| s.source != "releasing"),
            audio_duration: input.and_then(|input| input.audio_duration),
            inputs: provider.filter(|_| offers_host).map(|p| p.host_inputs()).unwrap_or_default(),
            default_input: provider.filter(|_| offers_host).and_then(|p| p.default_host_input()),
            supported_sources: sources,
        }
    }

    fn publish(&self, state: &mut State, device_id: &DeviceId) {
        if !state.observers.contains_key(device_id) {
            return;
        }
        let snapshot = self.snapshot(state, device_id);
        if let Some(observers) = state.observers.get_mut(device_id) {
            observers.retain(|observer| !observer.is_terminated());
            for observer in observers {
                observer.send(snapshot.clone());
            }
        }
    }

    fn publish_observed(&self, state: &mut State) {
        let devices: Vec<DeviceId> = state.observers.keys().cloned().collect();
        for device_id in devices {
            self.publish(state, &device_id);
        }
    }

    fn republish(&self) {
        self.publish_observed(&mut self.lock());
    }

    async fn set(
        self: Arc<Self>,
        selection: MicrophoneSelection,
        access: DeviceSessionAccess,
        cancelled: CancellationToken,
    ) -> TrailResult<MicrophoneState> {
        if cancelled.is_cancelled() {
            return Err(cancelled_error());
        }
        let device_id = access.device_id().clone();
        let (replaced, current) = {
            let mut state = self.lock();
            if state.closed {
                return Err(cancelled_error());
            }
            if state.stopping.contains_key(&device_id) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "The microphone source is changing. Try again.",
                )
                .retryable(true));
            }
            // The newest choice wins: one still preparing is cancelled, and this one starts after
            // it ends.
            let replaced = state.preparing.remove(&device_id);
            if let Some(replaced) = &replaced {
                replaced.cancelled.cancel();
            }
            (replaced, self.snapshot(&state, &device_id))
        };
        current.require_support()?;
        let validated = selection.validated(&device_id, current.application_id.as_deref())?;
        if validated.source == "off" {
            self.stop(&device_id, true).await?;
            return Ok(self.snapshot(&self.lock(), &device_id));
        }
        let provider = self.provider.clone().filter(|_| current.supported_sources.contains(&validated.source));
        let Some(provider) = provider else {
            let options = current.supported_sources.join(", ");
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!("This device supports {options}. Use off to restore the previous input."),
            ));
        };

        // A provider can start and finish inside `set`. Events queue in order until the
        // replacement commits, so a failed preparation never contributes to the current capture.
        let initial = Arc::new(Mutex::new(Some(Vec::new())));
        let (sink, mut events) = mpsc::unbounded_channel();
        let (finished, done) = watch::channel(());
        let preparation = {
            let mut state = self.lock();
            let preparation = Preparation { id: state.id(), cancelled: cancelled.clone(), done };
            state.preparing.insert(device_id.clone(), preparation.clone());
            preparation
        };
        let prepared = async {
            if let Some(mut replaced) = replaced {
                while replaced.done.changed().await.is_ok() {}
            }
            if preparation.cancelled.is_cancelled() {
                return Err(cancelled_error());
            }
            let buffer = initial.clone();
            let on_event = Arc::new(move |event| {
                let mut buffer = buffer.lock().unwrap_or_else(PoisonError::into_inner);
                match buffer.as_mut() {
                    Some(buffer) => buffer.push(event),
                    // Nobody listens once the source is replaced.
                    None => drop(sink.send(event)),
                }
            });
            provider.set(&validated, &access, &preparation.cancelled, on_event).await
        }
        .await;
        drop(finished);

        let outcome = self.commit(&device_id, &preparation, &validated, prepared).await;
        let committed = match outcome {
            Ok(()) => {
                let mut state = self.lock();
                self.end_current_input(&mut state, &device_id, None, false);
                let input_id = state.id();
                state.inputs.insert(device_id.clone(), Input::new(input_id, validated.clone()));
                self.record(&mut state, "selected", &validated, &device_id, None);
                // The first activity is part of the command's answer, even when the selected app
                // opened the microphone before the route was selected.
                let snapshot = initial.lock().unwrap_or_else(PoisonError::into_inner).take().unwrap_or_default();
                // Silence plays nothing and keeps no listener, so it never tracks a capture: a
                // start it saw here would have no finish.
                if validated.source != "silence" {
                    for event in snapshot {
                        self.receive(&mut state, event, &device_id, input_id, false);
                    }
                }
                self.publish(&mut state, &device_id);
                if validated.source != "silence"
                    && let Some(input) = state.inputs.get_mut(&device_id).filter(|input| input.id == input_id)
                {
                    let (inner, device) = (Arc::downgrade(&self), device_id.clone());
                    input._listener = Some(OwnedTask::spawn(async move {
                        while let Some(event) = events.recv().await {
                            let Some(inner) = Weak::upgrade(&inner) else { return };
                            let mut state = inner.lock();
                            inner.receive(&mut state, event, &device, input_id, true);
                        }
                    }));
                }
                Ok(self.snapshot(&state, &device_id))
            }
            Err(error) => Err(error),
        };
        let mut state = self.lock();
        if state.preparing.get(&device_id).is_some_and(|current| current.id == preparation.id) {
            state.preparing.remove(&device_id);
        }
        // Host authorization applies to every simulator, including idle ones.
        if current.permission != self.permission_for(&device_id) {
            self.publish_observed(&mut state);
        }
        committed
    }

    /// Whether the preparation that just ended may become the device's source.
    async fn commit(
        self: &Arc<Self>,
        device_id: &DeviceId,
        preparation: &Preparation,
        selection: &MicrophoneSelection,
        prepared: TrailResult<()>,
    ) -> TrailResult<()> {
        let newest = self.lock().preparing.get(device_id).is_some_and(|current| current.id == preparation.id);
        if let Err(error) = prepared {
            if !newest && error.code == TrailErrorCode::Cancelled {
                return Err(replaced_error());
            }
            if newest && error.code == TrailErrorCode::ActionOutcomeUnknown {
                let mut state = self.lock();
                if !state.inputs.contains_key(device_id) {
                    let input = Input::new(state.id(), MicrophoneSelection::of("releasing", None));
                    state.inputs.insert(device_id.clone(), input);
                    self.record(&mut state, "failed", selection, device_id, None);
                    self.publish(&mut state, device_id);
                }
            }
            return Err(error);
        }
        if !newest {
            return Err(replaced_error());
        }
        if preparation.cancelled.is_cancelled() || self.lock().closed {
            self.stop_quietly(device_id, false).await;
            return Err(cancelled_error());
        }
        Ok(())
    }

    fn receive(
        &self,
        state: &mut State,
        event: MicrophoneProviderEvent,
        device_id: &DeviceId,
        input_id: u64,
        notify: bool,
    ) {
        // A queued event of an old source may arrive after a replacement.
        let Some(input) = state.inputs.get_mut(device_id).filter(|input| input.id == input_id) else { return };
        let selection = input.selection.clone();
        match event {
            MicrophoneProviderEvent::Prepared { duration } => {
                if !duration.is_finite() || duration < 0.0 {
                    return;
                }
                input.audio_duration = Some(duration);
            }
            MicrophoneProviderEvent::Started => {
                if input.capture.is_some() {
                    return;
                }
                input.capture = Some(Capture::Active { since: self.clock.now() });
                self.record(state, "started", &selection, device_id, None);
                if selection.source == "speech" || selection.source == "file" {
                    (self.hooks.on_heard)(&selection);
                }
            }
            MicrophoneProviderEvent::Paused => {
                let (true, Some(Capture::Active { since })) = (selection.source == "host", input.capture) else {
                    return;
                };
                input.capture = Some(Capture::Paused { elapsed: self.clock.now().saturating_sub(since) });
                input.level = Some(0.0);
            }
            MicrophoneProviderEvent::Resumed => {
                let (true, Some(Capture::Paused { elapsed })) = (selection.source == "host", input.capture) else {
                    return;
                };
                input.capture = Some(Capture::Active { since: self.clock.now().saturating_sub(elapsed) });
            }
            MicrophoneProviderEvent::Level(sample) => {
                if !input.capture.is_some_and(Capture::injecting) || !sample.is_finite() {
                    return;
                }
                let level = sample.clamp(0.0, 1.0);
                if input.level == Some(level) {
                    return;
                }
                input.level = Some(level);
            }
            MicrophoneProviderEvent::Finished { duration } => {
                // The source stays selected: the next recording plays it again from the start.
                if input.capture.is_none() {
                    return;
                }
                input.capture = None;
                input.level = None;
                self.record(state, "finished", &selection, device_id, duration);
            }
            MicrophoneProviderEvent::Failed => self.end_current_input(state, device_id, None, true),
            MicrophoneProviderEvent::Released => {
                // The input is the device's own again: off, not silence.
                self.end_current_input(state, device_id, None, true);
                if notify {
                    self.publish(state, device_id);
                }
                return;
            }
        }
        if !state.inputs.contains_key(device_id) && self.sources(device_id).iter().any(|s| s == "silence") {
            let silence = MicrophoneSelection::of("silence", selection.application_id.as_deref());
            let input = Input::new(state.id(), silence);
            state.inputs.insert(device_id.clone(), input);
        }
        if notify {
            self.publish(state, device_id);
        }
    }

    fn end_current_input(&self, state: &mut State, device_id: &DeviceId, duration: Option<f64>, failed: bool) {
        let Some(input) = state.inputs.remove(device_id) else { return };
        if !failed && input.capture.is_none() && duration.is_none() {
            return;
        }
        let elapsed = input.capture.map(|capture| capture.duration(self.clock.now()));
        let kind = if failed { "failed" } else { "finished" };
        self.record(state, kind, &input.selection, device_id, duration.or(elapsed));
    }

    fn record(
        &self,
        state: &mut State,
        kind: &str,
        selection: &MicrophoneSelection,
        device_id: &DeviceId,
        duration: Option<f64>,
    ) {
        let event = MicrophoneEvent {
            source: selection.source.clone(),
            kind: kind.to_owned(),
            timestamp: (self.timestamp)(),
            duration,
            text: selection.text.clone(),
            file_name: selection.path.as_deref().map(file_name),
        };
        let events = state.history.entry(device_id.clone()).or_default();
        events.push(event.clone());
        // JSON escaping can expand a byte to six bytes. Keep room for fixed fields and the
        // response envelope even when every event carries a long utterance.
        let mut remaining: i64 = 32 * 1024;
        let kept = events
            .iter()
            .rev()
            .take(100)
            .take_while(|item| {
                let size = item.text.as_ref().map_or(0, String::len) + item.file_name.as_ref().map_or(0, String::len);
                remaining -= size as i64;
                remaining >= 0
            })
            .count();
        events.drain(..events.len() - kept);
        (self.hooks.on_event)(device_id, &event);
    }

    async fn stop_quietly(self: &Arc<Self>, device_id: &DeviceId, ending_session: bool) {
        if let Err(error) = self.stop_shared(device_id, false).await {
            LOG.debug("Could not release microphone simulation", &[("error", LogValue::error(&error))]);
            if ending_session {
                if let Some(provider) = &self.provider {
                    provider.discard(device_id).await;
                }
                let mut state = self.lock();
                state.inputs.remove(device_id);
                self.publish(&mut state, device_id);
            }
        }
    }

    async fn stop(self: &Arc<Self>, device_id: &DeviceId, explicit: bool) -> TrailResult<()> {
        self.stop_shared(device_id, explicit).await
    }

    /// Releases the device's source once, however many ask at the same time.
    async fn stop_shared(self: &Arc<Self>, device_id: &DeviceId, explicit: bool) -> TrailResult<()> {
        let (running, work) = {
            let mut state = self.lock();
            if let Some(running) = state.stopping.get(device_id) {
                (running.clone(), None)
            } else {
                let preparation = state.preparing.remove(device_id);
                if !state.inputs.contains_key(device_id) && preparation.is_none() {
                    return Ok(());
                }
                if let Some(preparation) = &preparation {
                    preparation.cancelled.cancel();
                }
                let previous = state.inputs.get(device_id).map(|input| input.selection.clone());
                self.end_current_input(&mut state, device_id, None, false);
                // A failed release stays retryable without claiming that a native route mutes the
                // app.
                let held = if self.sources(device_id).iter().any(|source| source == "silence") {
                    let application = previous.and_then(|previous| previous.application_id);
                    MicrophoneSelection::of("silence", application.as_deref())
                } else {
                    MicrophoneSelection::of("releasing", None)
                };
                let input = Input::new(state.id(), held);
                state.inputs.insert(device_id.clone(), input);
                let (sender, running) = watch::channel(None);
                state.stopping.insert(device_id.clone(), running.clone());
                (running, Some((preparation, sender)))
            }
        };
        if let Some((preparation, sender)) = work {
            // On a task of its own: a caller that gives up never leaves the release unfinished.
            let (inner, device_id) = (self.clone(), device_id.clone());
            tokio::spawn(async move { inner.release(device_id, preparation, explicit, sender).await });
        }
        let mut running = running;
        let outcome = running.wait_for(Option::is_some).await;
        match outcome {
            Ok(outcome) => outcome.clone().unwrap_or(Ok(())),
            Err(_) => Err(cancelled_error()),
        }
    }

    async fn release(
        self: Arc<Self>,
        device_id: DeviceId,
        preparation: Option<Preparation>,
        explicit: bool,
        done: watch::Sender<Option<TrailResult<()>>>,
    ) {
        if let Some(mut preparation) = preparation {
            while preparation.done.changed().await.is_ok() {}
        }
        let released = match &self.provider {
            Some(provider) => provider.stop(&device_id).await,
            None => Ok(()),
        };
        let mut state = self.lock();
        let off = MicrophoneSelection::of("off", None);
        match &released {
            Ok(()) => {
                state.inputs.remove(&device_id);
                if explicit {
                    self.record(&mut state, "selected", &off, &device_id, None);
                }
            }
            Err(_) => self.record(&mut state, "failed", &off, &device_id, None),
        }
        state.stopping.remove(&device_id);
        self.publish(&mut state, &device_id);
        done.send_replace(Some(released));
    }
}

fn file_name(path: &str) -> String {
    std::path::Path::new(path).file_name().unwrap_or_default().to_string_lossy().into_owned()
}
