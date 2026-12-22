use crate::cdp_connection::{
    CdpCloseCause, CdpConnection, CdpError, CdpEvent, CdpSession,
};
use crate::log::LOG;
use crate::react_native_models::{MetroEndpoint, MetroTarget};
use async_trait::async_trait;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;
use tokio::sync::watch;
use trail_base::{
    Buffering, ChangeSignal, ContinuousRuntimeClock, EventSender, EventStream, OnDrop, OwnedTask, SharedClock,
    TrailError, TrailErrorCode, event_stream,
};
use trail_logging::LogValue;

/// Why no turn on an app's debugger session could be given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReactNativeInspectorError {
    Cdp(CdpError),
    Trail(TrailError),
}

impl fmt::Display for ReactNativeInspectorError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cdp(error) => error.fmt(f),
            Self::Trail(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for ReactNativeInspectorError {}

impl From<CdpError> for ReactNativeInspectorError {
    fn from(error: CdpError) -> Self {
        Self::Cdp(error)
    }
}

fn locked<T>(state: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every change is complete under one lock, so a panic cannot leave it half changed.
    state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Default)]
struct SharedState {
    history: VecDeque<CdpEvent>,
    subscribers: HashMap<u64, (EventSender<CdpEvent>, i64)>,
    next_subscriber_id: u64,
    pump: Option<OwnedTask<()>>,
    ended: bool,
    live_count: usize,
}

/// What the pump has delivered: the connection's sequence of the last event, and whether the
/// socket ended.
#[derive(Debug, Clone, Copy, Default)]
struct Delivery {
    sequence: usize,
    ended: bool,
}

struct SharedInner {
    connection: CdpConnection,
    state: Mutex<SharedState>,
    delivery: watch::Sender<Delivery>,
}

/// One debugger session on an app, shared by every Tool that reads it.
///
/// A React Native that allows one debugger at a time drops the older session when a new one
/// opens, so Logs, Network and Components must not each open their own. The session enables the
/// Runtime domain once and keeps the console it replayed and what came after: each lease sees that
/// history as the replay of a session of its own, so a console backfill reads the same either way.
#[derive(Clone)]
pub struct SharedCdpSession(Arc<SharedInner>);

impl SharedCdpSession {
    pub const CONSOLE_HISTORY_LIMIT: usize = 1_000;

    pub fn new(connection: CdpConnection) -> Self {
        Self(Arc::new(SharedInner {
            connection,
            state: Mutex::default(),
            delivery: watch::Sender::new(Delivery::default()),
        }))
    }

    /// Attaches and enables the Runtime domain; its replay becomes the console history.
    pub async fn open(&self) -> Result<(), CdpError> {
        // Subscribe before the socket reads anything: every event the connection counts must reach
        // the pump, or waiting for the replay below would wait for an event that never comes.
        let (mut events, baseline) = self.0.connection.subscribe_counting_events(16_384);
        self.0.connection.start().await;
        let shared = Arc::downgrade(&self.0);
        let pump = OwnedTask::spawn(async move {
            while let Some(event) = events.next().await {
                let Some(shared) = shared.upgrade() else { return };
                shared.deliver(event);
            }
            if let Some(shared) = shared.upgrade() {
                shared.finish();
            }
        });
        locked(&self.0.state).pump = Some(pump);
        let replayed = match self.0.connection.call_marking_events("Runtime.enable", json!({})).await {
            Ok((_, replayed)) => replayed,
            Err(error) => {
                self.0.connection.close().await;
                return Err(error);
            }
        };
        // The replay reaches the history through the pump, which can run after the answer: wait
        // for it, so the first lease already sees the whole replay.
        // Events counted before the subscription never reach the pump: only wait past the baseline.
        if replayed > baseline {
            self.wait_for(|delivery| delivery.sequence >= replayed).await;
        }
        Ok(())
    }

    /// Returns once `reached` holds, or the session ended.
    async fn wait_for(&self, reached: impl Fn(&Delivery) -> bool) {
        let mut delivery = self.0.delivery.subscribe();
        // The sender lives as long as this handle, so waiting cannot fail.
        let _ = delivery.wait_for(|delivery| delivery.ended || reached(delivery)).await;
    }

    pub fn close_cause(&self) -> Option<CdpCloseCause> {
        self.0.connection.close_cause()
    }

    pub fn is_ended(&self) -> bool {
        locked(&self.0.state).ended
    }

    /// Returns when the socket has ended, for any reason.
    pub async fn wait_until_ended(&self) {
        self.wait_for(|_| false).await;
    }

    pub async fn close(&self) {
        self.0.connection.close().await;
    }

    /// The console history, then every event from now on, numbered for this reader from 1.
    /// Answers how many of them were history (the reader's "replay").
    fn subscribe(&self, limit: usize) -> (EventStream<CdpEvent>, usize, u64) {
        let (stream, sender, replayed, id) = {
            let mut state = locked(&self.0.state);
            let replayed = state.history.len();
            let (sender, stream) = event_stream(Buffering::Newest(limit.max(replayed + 1)));
            for (index, event) in state.history.iter().enumerate() {
                sender.send(CdpEvent { sequence: index + 1, ..event.clone() });
            }
            state.next_subscriber_id += 1;
            let id = state.next_subscriber_id;
            if state.ended {
                sender.finish();
                return (stream, replayed, id);
            }
            // Live events keep counting after the history this reader was given.
            let offset = replayed as i64 - state.live_count as i64;
            state.subscribers.insert(id, (sender.clone(), offset));
            (stream, sender, replayed, id)
        };
        let shared = Arc::downgrade(&self.0);
        sender.on_termination(move |_| {
            if let Some(shared) = shared.upgrade() {
                shared.unsubscribe(id);
            }
        });
        (stream, replayed, id)
    }
}

impl SharedInner {
    fn deliver(&self, event: CdpEvent) {
        let sequence = event.sequence;
        {
            let mut state = locked(&self.state);
            state.live_count += 1;
            if event.method == "Runtime.consoleAPICalled" || event.method == "Runtime.exceptionThrown" {
                state.history.push_back(event.clone());
                while state.history.len() > SharedCdpSession::CONSOLE_HISTORY_LIMIT {
                    state.history.pop_front();
                }
            }
            let live = state.live_count as i64;
            for (subscriber, offset) in state.subscribers.values() {
                let numbered = usize::try_from(live + offset).unwrap_or(0);
                subscriber.send(CdpEvent { sequence: numbered, ..event.clone() });
            }
        }
        self.delivery.send_modify(|delivery| delivery.sequence = delivery.sequence.max(sequence));
    }

    fn finish(&self) {
        let subscribers = {
            let mut state = locked(&self.state);
            state.ended = true;
            std::mem::take(&mut state.subscribers)
        };
        for (subscriber, _) in subscribers.into_values() {
            subscriber.finish();
        }
        self.delivery.send_modify(|delivery| delivery.ended = true);
    }

    fn unsubscribe(&self, id: u64) {
        // Finished and dropped after the lock: both touch the stream.
        let removed = locked(&self.state).subscribers.remove(&id);
        if let Some((subscriber, _)) = removed {
            subscriber.finish();
        }
    }
}

#[derive(Default)]
struct LeaseState {
    released: bool,
    replayed: Option<usize>,
    subscriptions: Vec<u64>,
}

/// One Tool's turn on a `SharedCdpSession`. `Runtime.enable` is already on: the lease answers it
/// with the console history as the replay. Closing (or dropping) gives the session back; the
/// socket stays.
pub struct CdpSessionLease {
    shared: SharedCdpSession,
    sessions: Weak<SessionsInner>,
    key: ReactNativeSessionKey,
    state: Mutex<LeaseState>,
}

impl CdpSessionLease {
    fn release(&self) {
        let subscriptions = {
            let mut state = locked(&self.state);
            if state.released {
                return;
            }
            state.released = true;
            std::mem::take(&mut state.subscriptions)
        };
        for id in subscriptions {
            self.shared.0.unsubscribe(id);
        }
        if let Some(sessions) = self.sessions.upgrade() {
            sessions.release(&self.key, &self.shared);
        }
    }
}

impl Drop for CdpSessionLease {
    fn drop(&mut self) {
        self.release();
    }
}

#[async_trait]
impl CdpSession for CdpSessionLease {
    async fn start(&self) {}

    async fn call_marking_events(&self, method: &str, params: Value) -> Result<(Value, usize), CdpError> {
        if locked(&self.state).released {
            return Err(CdpError::Closed("lease released".into()));
        }
        if method == "Runtime.enable" {
            let history = locked(&self.shared.0.state).history.len();
            return Ok((json!({}), locked(&self.state).replayed.unwrap_or(history)));
        }
        Ok((self.shared.0.connection.call(method, params).await?, 0))
    }

    async fn subscribe(&self, buffering_newest: usize) -> EventStream<CdpEvent> {
        let (stream, replayed, id) = self.shared.subscribe(buffering_newest);
        let mut state = locked(&self.state);
        state.replayed.get_or_insert(replayed);
        state.subscriptions.push(id);
        stream
    }

    async fn close(&self) {
        self.release();
    }
}

/// An app on one device, stable across relaunches (`logicalDeviceId` is per device and app).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ReactNativeSessionKey {
    pub application_id: String,
    pub device: String,
}

impl ReactNativeSessionKey {
    pub fn new(target: &MetroTarget) -> Self {
        let prefix = || target.id.split('-').find(|part| !part.is_empty()).unwrap_or(&target.id).to_owned();
        Self {
            application_id: target.app_id.clone().unwrap_or_else(|| target.title.clone()),
            device: target.logical_device_id.clone().unwrap_or_else(prefix),
        }
    }
}

struct Entry {
    shared: SharedCdpSession,
    target_id: String,
    leases: usize,
    idle_close: Option<OwnedTask<()>>,
}

type Opened = Option<Result<SharedCdpSession, CdpError>>;

#[derive(Default)]
struct SessionsState {
    entries: HashMap<ReactNativeSessionKey, Entry>,
    opening: HashMap<ReactNativeSessionKey, watch::Receiver<Opened>>,
    displaced: HashMap<ReactNativeSessionKey, String>,
}

pub type OpenCdpConnection =
    Arc<dyn Fn(&MetroTarget, &MetroEndpoint) -> Result<CdpConnection, CdpError> + Send + Sync>;

struct SessionsInner {
    open: OpenCdpConnection,
    idle_grace: Duration,
    clock: SharedClock,
    state: Mutex<SessionsState>,
    displacement_signal: ChangeSignal<()>,
}

/// The debugger sessions Trail holds, one per app on a device.
///
/// A Tool asks for a lease; the session opens with the first, is shared, and closes `idle_grace`
/// after the last lease goes. When another debugger takes the app, the app is **displaced**: no
/// lease is given until `clear_displacement`, so Trail never takes the app back on its own.
#[derive(Clone)]
pub struct ReactNativeInspectorSessions(Arc<SessionsInner>);

impl Default for ReactNativeInspectorSessions {
    fn default() -> Self {
        Self::new(
            Arc::new(|target, endpoint| CdpConnection::open(target, &endpoint.origin())),
            Self::IDLE_GRACE,
            ContinuousRuntimeClock::shared(),
        )
    }
}

impl ReactNativeInspectorSessions {
    pub const IDLE_GRACE: Duration = Duration::from_secs(30);

    pub fn new(open: OpenCdpConnection, idle_grace: Duration, clock: SharedClock) -> Self {
        Self(Arc::new(SessionsInner {
            open,
            idle_grace,
            clock,
            state: Mutex::default(),
            displacement_signal: ChangeSignal::new(),
        }))
    }

    /// Signals when an app is displaced by another debugger or taken back by Reconnect: the
    /// inspector status of every app on every device may have changed.
    pub fn displacement_changes(&self) -> EventStream<()> {
        self.0.displacement_signal.changes(None)
    }

    /// A turn on the app's session, opening it when nobody holds it.
    pub async fn lease(
        &self,
        target: &MetroTarget,
        endpoint: &MetroEndpoint,
    ) -> Result<CdpSessionLease, ReactNativeInspectorError> {
        let key = ReactNativeSessionKey::new(target);
        if let Some(reason) = locked(&self.0.state).displaced.get(&key) {
            return Err(ReactNativeInspectorError::Trail(displaced_error(&key, reason)));
        }
        // Declared before the wait, so it runs after the wait is over or given up.
        let _unclaimed = {
            let (inner, key) = (self.0.clone(), key.clone());
            OnDrop::new(move || inner.close_later_if_unclaimed(&key))
        };
        let shared = self.session(&key, target, endpoint).await?;
        {
            let mut state = locked(&self.0.state);
            let Some(entry) = state.entries.get_mut(&key).filter(|entry| Arc::ptr_eq(&entry.shared.0, &shared.0))
            else {
                return Err(CdpError::Closed("inspector session ended while opening".into()).into());
            };
            entry.leases += 1;
            entry.idle_close = None;
        }
        Ok(CdpSessionLease { shared, sessions: Arc::downgrade(&self.0), key, state: Mutex::default() })
    }

    /// Why the app is displaced, when another debugger took it.
    pub fn displacement(&self, target: &MetroTarget) -> Option<String> {
        locked(&self.0.state).displaced.get(&ReactNativeSessionKey::new(target)).cloned()
    }

    /// The user asked Trail to take the app again (Reconnect).
    pub fn clear_displacement(&self, target: &MetroTarget) {
        let removed = locked(&self.0.state).displaced.remove(&ReactNativeSessionKey::new(target));
        if removed.is_some() {
            self.0.displacement_signal.notify_all();
        }
    }

    /// Sessions Trail holds now (diagnostics and tests).
    pub fn open_session_count(&self) -> usize {
        locked(&self.0.state).entries.len()
    }

    async fn session(
        &self,
        key: &ReactNativeSessionKey,
        target: &MetroTarget,
        endpoint: &MetroEndpoint,
    ) -> Result<SharedCdpSession, CdpError> {
        let (mut opening, replaced) = {
            let mut state = locked(&self.0.state);
            let mut replaced = None;
            if let Some(entry) = state.entries.get(key) {
                // Same app instance: share it. A relaunch (new target) replaces the old session.
                if entry.target_id == target.id && !entry.shared.is_ended() {
                    return Ok(entry.shared.clone());
                }
                replaced = state.entries.remove(key);
            }
            let opening = match state.opening.get(key) {
                Some(pending) => pending.clone(),
                None => {
                    let (sender, receiver) = watch::channel(None);
                    state.opening.insert(key.clone(), receiver.clone());
                    tokio::spawn(open_session(
                        self.0.clone(),
                        key.clone(),
                        target.clone(),
                        endpoint.clone(),
                        sender,
                    ));
                    receiver
                }
            };
            (opening, replaced)
        };
        if let Some(entry) = replaced {
            entry.shared.close().await;
        }
        let opened = opening.wait_for(Option::is_some).await.map(|value| value.clone());
        match opened {
            Ok(Some(result)) => result,
            _ => Err(CdpError::Closed("inspector session ended while opening".into())),
        }
    }
}

/// Opens a session and records it before anyone waiting on it hears of it.
async fn open_session(
    inner: Arc<SessionsInner>,
    key: ReactNativeSessionKey,
    target: MetroTarget,
    endpoint: MetroEndpoint,
    sender: watch::Sender<Opened>,
) {
    let opened = async {
        let shared = SharedCdpSession::new((inner.open)(&target, &endpoint)?);
        shared.open().await?;
        Ok::<_, CdpError>(shared)
    }
    .await;
    {
        let mut state = locked(&inner.state);
        state.opening.remove(&key);
        if let Ok(shared) = &opened {
            let entry = Entry { shared: shared.clone(), target_id: target.id.clone(), leases: 0, idle_close: None };
            state.entries.insert(key.clone(), entry);
            let (inner, key, shared) = (Arc::downgrade(&inner), key.clone(), shared.clone());
            tokio::spawn(async move {
                shared.wait_until_ended().await;
                if let Some(inner) = inner.upgrade() {
                    inner.ended(&key, &shared);
                }
            });
        }
    }
    sender.send_replace(Some(opened));
    // Every caller that gave up already ran its own check, possibly before the session was here.
    if sender.receiver_count() == 0 {
        inner.close_later_if_unclaimed(&key);
    }
}

impl SessionsInner {
    fn release(self: &Arc<Self>, key: &ReactNativeSessionKey, shared: &SharedCdpSession) {
        let mut state = locked(&self.state);
        let Some(entry) = state.entries.get_mut(key).filter(|entry| Arc::ptr_eq(&entry.shared.0, &shared.0)) else {
            return;
        };
        entry.leases = entry.leases.saturating_sub(1);
        if entry.leases == 0 {
            entry.idle_close = self.idle_close(key, shared);
        }
    }

    fn close_later_if_unclaimed(self: &Arc<Self>, key: &ReactNativeSessionKey) {
        let mut state = locked(&self.state);
        if let Some(entry) = state.entries.get_mut(key)
            && entry.leases == 0
            && entry.idle_close.is_none()
        {
            entry.idle_close = self.idle_close(key, &entry.shared);
        }
    }

    fn idle_close(self: &Arc<Self>, key: &ReactNativeSessionKey, shared: &SharedCdpSession) -> Option<OwnedTask<()>> {
        // A lease dropped as the runtime shuts down has nothing left to schedule on.
        tokio::runtime::Handle::try_current().ok()?;
        let (inner, key, shared) = (Arc::downgrade(self), key.clone(), shared.clone());
        let (clock, grace) = (self.clock.clone(), self.idle_grace);
        Some(OwnedTask::spawn(async move {
            clock.sleep_for(grace).await;
            if let Some(inner) = inner.upgrade() {
                inner.close_if_idle(&key, &shared);
            }
        }))
    }

    fn close_if_idle(&self, key: &ReactNativeSessionKey, shared: &SharedCdpSession) {
        let removed = {
            let mut state = locked(&self.state);
            match state.entries.get(key) {
                Some(entry) if Arc::ptr_eq(&entry.shared.0, &shared.0) && entry.leases == 0 => {
                    state.entries.remove(key)
                }
                _ => None,
            }
        };
        if let Some(entry) = removed {
            // On its own task: dropping the entry cancels the idle timer this runs in.
            tokio::spawn(async move { entry.shared.close().await });
        }
    }

    fn ended(&self, key: &ReactNativeSessionKey, shared: &SharedCdpSession) {
        let displaced = match shared.close_cause() {
            Some(CdpCloseCause::Displaced(reason)) => Some(reason),
            _ => None,
        };
        let removed = {
            let mut state = locked(&self.state);
            if let Some(reason) = &displaced {
                state.displaced.insert(key.clone(), reason.clone());
            }
            match state.entries.get(key) {
                Some(entry) if Arc::ptr_eq(&entry.shared.0, &shared.0) => state.entries.remove(key),
                _ => None,
            }
        };
        drop(removed);
        if displaced.is_some() {
            self.displacement_signal.notify_all();
            LOG.debug(
                "Another debugger took the app; Trail waits for Reconnect",
                &[("app", LogValue::hash(&key.application_id))],
            );
        }
    }
}

fn displaced_error(key: &ReactNativeSessionKey, reason: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Another debugger took this app's JavaScript; reconnect to read it again.",
    )
    .detail("applicationId", key.application_id.clone())
    .detail("reason", "inspector_displaced")
    .detail("detail", reason.chars().take(200).collect::<String>())
}
