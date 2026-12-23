//! One explicit choice of the simulator's input on the Mac: the Mac's default input, or a fixed
//! device such as Trail Microphone.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use dispatch2::DispatchQueue;
use tokio::sync::oneshot;
use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::native::CoreSimulatorAudioPort;
use crate::stream::{CallbackQueue, media_queue};

pub(crate) const SYSTEM_DEFAULT: &str = "__sim__hostUseSystemDefaultDeviceUID";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(4);

/// The `reason` detail of the error when the simulator does not offer the requested input.
pub const INPUT_NOT_OFFERED: &str = "input_not_offered";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosSimulatorAudioSelection {
    pub input_uid: String,
    /// The Mac's default input, when it has one.
    pub default_input_uid: Option<String>,
}

impl IosSimulatorAudioSelection {
    pub fn follows_system_default(&self) -> bool {
        self.input_uid == SYSTEM_DEFAULT
    }
}

/// What the simulator reads as its microphone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosSimulatorAudioInput {
    /// The Mac's default input, following it when it changes.
    Host,
    /// One Mac audio device, by its unique ID.
    Device { uid: String },
}

impl IosSimulatorAudioInput {
    fn uid(&self) -> &str {
        match self {
            Self::Host => SYSTEM_DEFAULT,
            Self::Device { uid } => uid,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosSimulatorAudioState {
    pub input: String,
    pub output: String,
    pub default_input: Option<String>,
}

impl IosSimulatorAudioState {
    fn selection(&self, requiring_default: bool) -> TrailResult<IosSimulatorAudioSelection> {
        let default_input = self.default_input.clone().filter(|uid| !uid.is_empty() && uid != SYSTEM_DEFAULT);
        if requiring_default && default_input.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Choose a default sound input on the Mac and try again.",
            )
            .retryable(true));
        }
        Ok(IosSimulatorAudioSelection { input_uid: self.input.clone(), default_input_uid: default_input })
    }
}

/// Told the input the simulator now has, or `None` when the available devices changed.
pub type SelectionChanged = Box<dyn Fn(Option<String>) + Send + Sync>;
pub type RouteCompletion = Box<dyn FnOnce(TrailResult<()>) + Send>;

/// The simulator's audio routing as its host service exposes it.
pub trait IosSimulatorAudioPort: Send + Sync {
    fn read(&self) -> TrailResult<IosSimulatorAudioState>;
    fn observe(&self, on_change: SelectionChanged) -> TrailResult<()>;
    fn stop_observing(&self);
    fn route_input(&self, uid: &str, queue: &DispatchQueue, completion: RouteCompletion) -> TrailResult<()>;
    /// The guest's sound, which is a choice of its own: the input stays as it is.
    fn route_output(&self, uid: &str, queue: &DispatchQueue, completion: RouteCompletion) -> TrailResult<()>;
}

pub type AudioPortOpener = Box<dyn Fn() -> TrailResult<Arc<dyn IosSimulatorAudioPort>> + Send + Sync>;
pub type InputChanged = Arc<dyn Fn() + Send + Sync>;

/// Who holds the simulator's input. A competing choice is recorded on the callback thread, scoped
/// to one observation: the proxy can report several choices before the route reads the latest one.
enum Holding {
    /// `replaced` is the previous selection while a change to `selected` is in flight.
    Active {
        selected: String,
        replaced: Option<String>,
    },
    Restoring {
        to: String,
        from: String,
    },
    Lost,
}

struct Ownership(Mutex<Holding>);

impl Ownership {
    fn new(selected: &str) -> Self {
        Self(Mutex::new(Holding::Active { selected: selected.to_owned(), replaced: None }))
    }

    fn lock(&self) -> MutexGuard<'_, Holding> {
        // Every update replaces the whole value.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn retained(&self) -> bool {
        !matches!(*self.lock(), Holding::Lost)
    }

    /// Whether the change is one the caller should hear about.
    fn record(&self, input: Option<&str>) -> bool {
        let mut holding = self.lock();
        let Some(input) = input.filter(|input| !input.is_empty()) else { return true };
        match &*holding {
            Holding::Lost => return false,
            Holding::Active { selected, replaced } => {
                if input == selected || Some(input) == replaced.as_deref() {
                    return true;
                }
            }
            Holding::Restoring { to, from } => {
                if input == from {
                    return true;
                }
                if input == to {
                    return false;
                }
            }
        }
        *holding = Holding::Lost;
        true
    }

    fn change(&self, input: &str) -> bool {
        let mut holding = self.lock();
        let Holding::Active { selected, .. } = &*holding else { return false };
        let replaced = Some(selected.clone());
        *holding = Holding::Active { selected: input.to_owned(), replaced };
        true
    }

    fn settle(&self) {
        let mut holding = self.lock();
        if let Holding::Active { replaced, .. } = &mut *holding {
            *replaced = None;
        }
    }

    fn begin_restore(&self, input: &str) -> bool {
        let mut holding = self.lock();
        let Holding::Active { selected, .. } = &*holding else { return false };
        let from = selected.clone();
        *holding = Holding::Restoring { to: input.to_owned(), from };
        true
    }

    fn end_restore(&self) {
        let mut holding = self.lock();
        if let Holding::Restoring { from, .. } = &*holding {
            let selected = from.clone();
            *holding = Holding::Active { selected, replaced: None };
        }
    }

    fn release(&self) {
        *self.lock() = Holding::Lost;
    }
}

/// What runs when a write's reply arrives, or when its caller stops waiting.
type Continuation = Box<dyn FnOnce(&Arc<Connection>, &mut State, TrailResult<IosSimulatorAudioState>) + Send>;
type Responder<T> = oneshot::Sender<TrailResult<T>>;

struct Pending {
    call: u64,
    token: u64,
    port: Arc<dyn IosSimulatorAudioPort>,
    from: IosSimulatorAudioState,
    target: String,
    restoring: bool,
    set_original: bool,
    continuation: Continuation,
}

/// The write being made.
struct Write {
    port: Arc<dyn IosSimulatorAudioPort>,
    from: IosSimulatorAudioState,
    to: String,
    restoring: bool,
    call: u64,
}

#[derive(Default)]
struct State {
    port: Option<Arc<dyn IosSimulatorAudioPort>>,
    ownership: Option<Arc<Ownership>>,
    /// The input this route selected.
    target: Option<String>,
    /// The input before the first selection, for restore.
    original: Option<String>,
    /// The input a selection in flight replaces.
    pending_from: Option<String>,
    changing: bool,
    pending_selection: Option<u64>,
    restore_requested: bool,
    pending: Option<Pending>,
    next_identifier: u64,
    runtime: Option<tokio::runtime::Handle>,
}

impl State {
    fn identifier(&mut self) -> u64 {
        self.next_identifier += 1;
        self.next_identifier
    }
}

/// CoreSimulator lookups and forwarded property reads can wait for IPC. Everything runs on one
/// serial queue, which also keeps the descriptor on it for its lifetime.
struct Connection {
    queue: CallbackQueue,
    open: AudioPortOpener,
    clock: SharedClock,
    /// Only locked on the queue.
    state: Mutex<State>,
}

/// Retain this object through teardown, including a retry if restoring the input that was there
/// before fails.
pub struct IosSimulatorAudioRoute {
    connection: Arc<Connection>,
}

/// Resumes the call's write as cancelled when its caller stops waiting.
struct CancelGuard {
    connection: Arc<Connection>,
    call: u64,
    armed: bool,
}

impl Drop for CancelGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let connection = self.connection.clone();
        let call = self.call;
        self.connection.queue.exec_async(move || {
            let mut state = connection.lock();
            if state.pending.as_ref().is_some_and(|pending| pending.call == call)
                && let Some(pending) = state.pending.take()
            {
                // The reply may still come: the selection stays pending until it does.
                state.changing = false;
                (pending.continuation)(&connection, &mut state, Err(cancelled()));
            }
        });
    }
}

fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The simulator audio request was cancelled.")
}

fn busy() -> TrailError {
    TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "The simulator is still changing its audio input. Try again.")
        .retryable(true)
}

fn rejected() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The simulator does not offer the selected input device.")
        .detail("reason", INPUT_NOT_OFFERED)
}

fn changed() -> TrailError {
    TrailError::new(
        TrailErrorCode::DeviceChanged,
        "The simulator audio route changed. Check the selected input and try again.",
    )
    .retryable(true)
}

fn reply<T>(responder: Responder<T>, result: TrailResult<T>) {
    // A caller that stopped waiting dropped the other end.
    let _ = responder.send(result);
}

/// One request: its connection, its number and where the answer goes.
type Operation<T> = Box<dyn FnOnce(&Arc<Connection>, &mut State, u64, Responder<T>) + Send>;

impl Connection {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn request<T: Send + 'static>(
        self: &Arc<Self>,
        operation: &'static str,
        body: Operation<T>,
    ) -> TrailResult<T> {
        let (sender, receiver) = oneshot::channel();
        let call = {
            static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
            NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        };
        let mut guard = CancelGuard { connection: self.clone(), call, armed: true };
        let connection = self.clone();
        let runtime = tokio::runtime::Handle::current();
        self.queue.exec_async(move || {
            if sender.is_closed() {
                return;
            }
            let mut state = connection.lock();
            state.runtime = Some(runtime);
            body(&connection, &mut state, call, sender);
        });
        let deadline = self.clock.now().saturating_add(u64::try_from(REQUEST_TIMEOUT.as_nanos()).unwrap_or(u64::MAX));
        tokio::select! {
            biased;
            result = receiver => {
                guard.armed = false;
                result.unwrap_or_else(|_| Err(cancelled()))
            }
            () = self.clock.sleep_until(deadline) => Err(TrailError::new(
                TrailErrorCode::Timeout,
                "The operation exceeded its deadline.",
            )
            .retryable(true)
            .detail("operation", format!("ios_simulator.audio_input.{operation}"))),
        }
    }

    /// The current route; a choice made elsewhere ends this route's ownership.
    fn current(&self, state: &mut State) -> TrailResult<IosSimulatorAudioState> {
        let current = match &state.port {
            Some(port) => port.read()?,
            None => (self.open)()?.read()?,
        };
        if !state.changing
            && let Some(target) = &state.target
            && current.input != *target
            && (state.pending_selection.is_none() || Some(&current.input) != state.pending_from.as_ref())
        {
            if let Some(ownership) = &state.ownership {
                ownership.record(Some(&current.input));
            }
            state.original = None;
        }
        Ok(current)
    }

    fn owns_selection(&self, state: &mut State) -> TrailResult<bool> {
        let (Some(ownership), Some(target)) = (state.ownership.clone(), state.target.clone()) else {
            return Ok(false);
        };
        if !ownership.retained() {
            return Ok(false);
        }
        Ok(self.current(state)?.input == target && ownership.retained())
    }

    fn select(
        self: &Arc<Self>,
        state: &mut State,
        call: u64,
        uid: String,
        on_change: InputChanged,
        responder: Responder<IosSimulatorAudioSelection>,
    ) {
        if state.changing {
            return reply(responder, Err(busy()));
        }
        if let (Some(port), Some(ownership), Some(target)) =
            (state.port.clone(), state.ownership.clone(), state.target.clone())
        {
            return self.retarget(state, call, port, ownership, target, uid, responder);
        }
        let host = uid == SYSTEM_DEFAULT;
        let prepared = (self.open)().and_then(|port| {
            let ownership = Arc::new(Ownership::new(&uid));
            let observer = ownership.clone();
            port.observe(Box::new(move |input| {
                if observer.record(input.as_deref()) {
                    on_change();
                }
            }))?;
            let read = port.read().and_then(|before| {
                let selection = before.selection(host)?;
                if !ownership.retained() {
                    return Err(changed());
                }
                Ok((before, selection))
            });
            match read {
                Ok((before, selection)) => Ok((port, ownership, before, selection)),
                Err(error) => {
                    ownership.release();
                    port.stop_observing();
                    Err(error)
                }
            }
        });
        let (port, ownership, before, selection) = match prepared {
            Ok(prepared) => prepared,
            Err(error) => return reply(responder, Err(error)),
        };
        state.port = Some(port.clone());
        state.ownership = Some(ownership.clone());
        state.target = Some(uid.clone());
        if selection.input_uid == uid {
            return reply(responder, Ok(selection));
        }
        // A fixed device can have the same UID as today's default. Save the guest's own choice so
        // teardown pins that device again.
        self.change(
            state,
            Write { port, from: before, to: uid, restoring: false, call },
            Box::new(move |_, _, after| {
                let result = after.and_then(|after| {
                    if !ownership.retained() {
                        return Err(changed());
                    }
                    ownership.settle();
                    after.selection(host)
                });
                reply(responder, result);
            }),
        );
    }

    /// A later choice by the route that already holds the input.
    #[allow(clippy::too_many_arguments)]
    fn retarget(
        self: &Arc<Self>,
        state: &mut State,
        call: u64,
        port: Arc<dyn IosSimulatorAudioPort>,
        ownership: Arc<Ownership>,
        target: String,
        uid: String,
        responder: Responder<IosSimulatorAudioSelection>,
    ) {
        let host = uid == SYSTEM_DEFAULT;
        let current = self.current(state).and_then(|current| {
            if current.input != target || !ownership.retained() {
                return Err(changed());
            }
            let selection = current.selection(host)?;
            Ok((current, selection))
        });
        let (current, selection) = match current {
            Ok(current) => current,
            Err(error) => return reply(responder, Err(error)),
        };
        if uid == target {
            return reply(responder, Ok(selection));
        }
        if !ownership.change(&uid) {
            return reply(responder, Err(changed()));
        }
        state.target = Some(uid.clone());
        let previous = current.input.clone();
        self.change(
            state,
            Write { port: port.clone(), from: current, to: uid, restoring: false, call },
            Box::new(move |_, state, after| match after {
                Ok(after) => {
                    let result = if ownership.retained() {
                        ownership.settle();
                        after.selection(host)
                    } else {
                        Err(changed())
                    };
                    reply(responder, result);
                }
                Err(error) => {
                    // A write that did not take leaves the previous selection in place and ours.
                    match port.read() {
                        Ok(reread) if reread.input == previous && ownership.retained() => {
                            state.target = Some(previous.clone());
                            ownership.change(&previous);
                            ownership.settle();
                        }
                        Ok(_) => {}
                        Err(cause) => LOG
                            .debug("Could not reread the simulator audio input", &[("cause", LogValue::error(&cause))]),
                    }
                    reply(responder, Err(error));
                }
            }),
        );
    }

    /// Restores the input that was there before; `expected` limits the retry to one ownership.
    fn restore(
        self: &Arc<Self>,
        state: &mut State,
        call: u64,
        expected: Option<Arc<Ownership>>,
        responder: Responder<bool>,
    ) {
        let (Some(port), Some(ownership)) = (state.port.clone(), state.ownership.clone()) else {
            return reply(responder, Ok(false));
        };
        if expected.is_some_and(|expected| !Arc::ptr_eq(&expected, &ownership)) {
            return reply(responder, Ok(false));
        }
        if state.changing {
            if state.pending_selection.is_some() {
                state.restore_requested = true;
            }
            return reply(responder, Err(busy()));
        }
        if let (Some(original), Some(target)) = (state.original.clone(), state.target.clone())
            && ownership.retained()
        {
            let current = match port.read() {
                Ok(current) => current,
                Err(error) => return reply(responder, Err(error)),
            };
            // A cancelled call can still be in flight in the service. Keep the original input
            // until a reply or a visible change resolves that ambiguity.
            if state.pending_selection.is_some() && Some(&current.input) == state.pending_from.as_ref() {
                state.restore_requested = true;
                return reply(responder, Err(busy()));
            }
            if current.input == target && ownership.begin_restore(&original) {
                return self.change(
                    state,
                    Write { port, from: current, to: original, restoring: true, call },
                    Box::new(move |_, state, after| {
                        let result = after.map(|_| {
                            Self::clear(state);
                            true
                        });
                        ownership.end_restore();
                        reply(responder, result);
                    }),
                );
            }
        }
        Self::clear(state);
        reply(responder, Ok(false));
    }

    fn clear(state: &mut State) {
        if let Some(ownership) = state.ownership.take() {
            ownership.release();
        }
        if let Some(port) = state.port.take() {
            port.stop_observing();
        }
        state.target = None;
        state.original = None;
        state.pending_from = None;
        state.pending_selection = None;
        state.restore_requested = false;
    }

    /// Writes the input and runs `continuation` with the route read back.
    fn change(self: &Arc<Self>, state: &mut State, write: Write, continuation: Continuation) {
        let Write { port, from, to, restoring, call } = write;
        state.changing = true;
        let token = state.identifier();
        let mut set_original = false;
        if !restoring {
            if state.original.is_none() {
                state.original = Some(from.input.clone());
                set_original = true;
            }
            state.pending_from = Some(from.input.clone());
            state.pending_selection = Some(token);
        }
        state.pending = Some(Pending {
            call,
            token,
            port: port.clone(),
            from,
            target: to.clone(),
            restoring,
            set_original,
            continuation,
        });
        let connection = Arc::downgrade(self);
        let sent = port.route_input(
            &to,
            &self.queue,
            Box::new(move |result| {
                let Some(connection) = connection.upgrade() else { return };
                let queue = connection.queue.clone();
                queue.exec_async(move || {
                    let mut state = connection.lock();
                    connection.replied(&mut state, token, result);
                });
            }),
        );
        if let Err(error) = sent
            && let Some(pending) = state.pending.take()
        {
            if state.pending_selection == Some(token) && pending.set_original {
                state.original = None;
            }
            self.acknowledge(state, token);
            state.changing = false;
            (pending.continuation)(self, state, Err(error));
        }
    }

    fn replied(self: &Arc<Self>, state: &mut State, token: u64, result: TrailResult<()>) {
        if state.pending.as_ref().is_none_or(|pending| pending.token != token) {
            // Nobody waits for this write any more.
            return self.acknowledge(state, token);
        }
        let Some(pending) = state.pending.take() else { return };
        self.acknowledge(state, token);
        let after = result.and_then(|()| pending.port.read());
        let after = match after {
            Ok(after) => after,
            Err(error) => {
                state.changing = false;
                return (pending.continuation)(self, state, Err(error));
            }
        };
        let Pending { call, port, from, target, restoring, set_original, continuation, .. } = pending;
        if !restoring && after.input != target && after.input != from.input {
            // The simulator offers only devices that can be a default input, and routes any other
            // UID to an input of its own choosing, often the Mac's microphone. Put the guest's
            // input back rather than leave it listening to something nobody asked for.
            if set_original {
                state.original = None;
            }
            return self.change(
                state,
                Write { port, from: after, to: from.input, restoring: true, call },
                Box::new(move |connection, state, put_back| {
                    if let Err(error) = put_back {
                        LOG.debug(
                            "Could not put back the simulator audio input",
                            &[("cause", LogValue::error(&error))],
                        );
                    }
                    continuation(connection, state, Err(rejected()));
                }),
            );
        }
        state.changing = false;
        // The output is another choice, made on its own (`IosSimulatorSoundRoute`): it may change
        // meanwhile.
        if after.input != target {
            // Another input in place now belongs to someone else, unless this route selected it
            // before this change.
            if !restoring && (after.input != from.input || set_original) {
                state.original = None;
            }
            return continuation(self, state, Err(changed()));
        }
        continuation(self, state, Ok(after));
    }

    fn acknowledge(self: &Arc<Self>, state: &mut State, token: u64) {
        if state.pending_selection != Some(token) {
            return;
        }
        state.pending_selection = None;
        state.pending_from = None;
        let Some(ownership) = state.ownership.clone().filter(|_| state.restore_requested) else { return };
        state.restore_requested = false;
        // Off may have arrived while the service still showed the old input. Retry against this
        // selection only, even if the original caller has gone away.
        let Some(runtime) = state.runtime.clone() else { return };
        let connection = self.clone();
        runtime.spawn(async move {
            let retry = connection
                .request(
                    "restore",
                    Box::new(move |connection, state, call, responder| {
                        connection.restore(state, call, Some(ownership), responder);
                    }),
                )
                .await;
            if let Err(error) = retry {
                LOG.debug("Could not restore the late simulator audio route", &[("cause", LogValue::error(&error))]);
            }
        });
    }
}

type RouteFuture<'a, T> = Pin<Box<dyn Future<Output = TrailResult<T>> + Send + 'a>>;

impl IosSimulatorAudioRoute {
    pub fn new(udid: &str) -> Self {
        let udid = udid.to_owned();
        Self::with_port(
            Box::new(move || {
                CoreSimulatorAudioPort::open(&udid).map(|port| Arc::new(port) as Arc<dyn IosSimulatorAudioPort>)
            }),
            ContinuousRuntimeClock::shared(),
        )
    }

    pub fn with_port(open: AudioPortOpener, clock: SharedClock) -> Self {
        Self {
            connection: Arc::new(Connection {
                queue: media_queue("dev.trail.ios-simulator.audio-input"),
                open,
                clock,
                state: Mutex::default(),
            }),
        }
    }

    pub fn read(&self) -> RouteFuture<'_, IosSimulatorAudioSelection> {
        Box::pin(self.connection.request(
            "read",
            Box::new(|connection, state, _, responder| {
                reply(responder, connection.current(state).and_then(|current| current.selection(false)));
            }),
        ))
    }

    /// An external input selection ends ownership even if the same input is selected again before
    /// the next read. The default device can disappear while the guest still follows System.
    pub fn owns_selection(&self) -> RouteFuture<'_, bool> {
        Box::pin(self.connection.request(
            "ownership",
            Box::new(|connection, state, _, responder| reply(responder, connection.owns_selection(state))),
        ))
    }

    /// Selects an input and keeps the one that was there before for `restore`. Selecting another
    /// input later keeps that original. The callback signals that the caller should read the route
    /// again. It may also fire for the selection itself.
    pub fn select(
        &self,
        input: &IosSimulatorAudioInput,
        on_change: InputChanged,
    ) -> RouteFuture<'_, IosSimulatorAudioSelection> {
        let uid = input.uid().to_owned();
        Box::pin(self.connection.request(
            "select",
            Box::new(move |connection, state, call, responder| {
                connection.select(state, call, uid, on_change, responder);
            }),
        ))
    }

    pub fn select_host(&self, on_change: InputChanged) -> RouteFuture<'_, IosSimulatorAudioSelection> {
        self.select(&IosSimulatorAudioInput::Host, on_change)
    }

    /// False if no change was needed or someone else selected a different input.
    pub fn restore(&self) -> RouteFuture<'_, bool> {
        Box::pin(self.connection.request(
            "restore",
            Box::new(|connection, state, call, responder| connection.restore(state, call, None, responder)),
        ))
    }
}

#[cfg(test)]
mod tests;
