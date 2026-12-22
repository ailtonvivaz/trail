//! What a Session generation lets a companion of the daemon read while it lives, without a lease.

use std::collections::HashMap;
use std::fmt;
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use trail_base::{Buffering, DeviceId, EventSender, EventStream, TrailResult, event_stream};
use trail_runtime::GenerationToken;

use super::session_slot::SessionSlot;

/// What a Session generation lets a passive companion read while it lives. It holds no
/// lease: it never opens, keeps or extends a Session, and idle retirement ignores it. It is valid
/// for one generation; every call after the generation starts retiring fails `session_stale`.
/// A failure through it never retires the generation (a real loss reaches the Runtime through the
/// device's own liveness, not through a companion's read).
///
/// Only the Runtime hands these out (`RuntimeCoordinator::session_generations`), opens them with
/// the generation and fences them before the teardown starts. It is not a cached Session: it
/// serves no user request and outlives nothing.
#[derive(Clone)]
pub struct PassiveSessionAccess {
    slot: Arc<SessionSlot>,
    token: GenerationToken,
}

impl PassiveSessionAccess {
    pub(crate) fn new(slot: Arc<SessionSlot>, token: GenerationToken) -> Self {
        Self { slot, token }
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.token.device_id
    }

    pub fn session_id(&self) -> &str {
        &self.token.session_id
    }

    pub fn generation(&self) -> u64 {
        self.token.ordinal
    }

    /// Runs `body` on the platform connection of this generation, as the trait `C` (written
    /// `dyn Trait`). The call is aborted (its task cancelled) when the generation starts retiring,
    /// not waited for.
    pub async fn with_platform_connection<C, T, F, Fut>(&self, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        T: Send + 'static,
        F: FnOnce(Arc<C>) -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<T>> + Send + 'static,
    {
        self.slot.with_passive_connection::<C, T, F, Fut>(&self.token, body).await
    }
}

impl fmt::Debug for PassiveSessionAccess {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PassiveSessionAccess")
            .field("device_id", &self.token.device_id)
            .field("session_id", &self.token.session_id)
            .field("generation", &self.token.ordinal)
            .finish()
    }
}

/// A Session generation of a device appearing or going away, for passive companions.
#[derive(Debug, Clone)]
pub enum SessionGenerationEvent {
    /// The generation passed its acquisition and is about to be handed to its first owner.
    Ready(PassiveSessionAccess),
    /// Retirement began: the access is already fenced, and the teardown (`sessionEnd`, connection
    /// shutdown) has not started.
    Ending { session_id: String, generation: u64 },
}

#[derive(Default)]
struct HubState {
    live: HashMap<DeviceId, PassiveSessionAccess>,
    subscribers: HashMap<DeviceId, HashMap<u64, EventSender<SessionGenerationEvent>>>,
    next_subscriber_id: u64,
    finished: bool,
}

/// Fans the generations of every device's Session out to subscribers. Owned by the
/// `RuntimeCoordinator`, so it outlives a slot that a stop or restart replaces. Creates nothing:
/// it only relays what the slots publish.
#[derive(Default)]
pub(crate) struct SessionGenerationHub {
    state: Arc<Mutex<HubState>>,
}

fn lock(state: &Mutex<HubState>) -> MutexGuard<'_, HubState> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl SessionGenerationHub {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// The live generation of `device_id`, if any, on subscribe; then each change. Never opens a
    /// Session.
    pub(crate) fn stream(&self, device_id: &DeviceId) -> EventStream<SessionGenerationEvent> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let subscriber_id = {
            let mut state = lock(&self.state);
            if state.finished {
                None
            } else {
                state.next_subscriber_id = state.next_subscriber_id.wrapping_add(1);
                let id = state.next_subscriber_id;
                state.subscribers.entry(device_id.clone()).or_default().insert(id, sender.clone());
                if let Some(live) = state.live.get(device_id) {
                    sender.send(SessionGenerationEvent::Ready(live.clone()));
                }
                Some(id)
            }
        };
        let Some(subscriber_id) = subscriber_id else {
            sender.finish();
            return stream;
        };
        let weak: Weak<Mutex<HubState>> = Arc::downgrade(&self.state);
        let device_id = device_id.clone();
        sender.on_termination(move |_| {
            let Some(state) = weak.upgrade() else { return };
            // The sender this removes is dropped after the lock: dropping it touches the stream.
            let removed = {
                let mut state = lock(&state);
                let removed =
                    state.subscribers.get_mut(&device_id).and_then(|subscribers| subscribers.remove(&subscriber_id));
                if state.subscribers.get(&device_id).is_some_and(HashMap::is_empty) {
                    state.subscribers.remove(&device_id);
                }
                removed
            };
            drop(removed);
        });
        stream
    }

    pub(crate) fn publish(&self, access: PassiveSessionAccess) {
        let targets: Vec<EventSender<SessionGenerationEvent>> = {
            let mut state = lock(&self.state);
            if state.finished {
                return;
            }
            state.live.insert(access.device_id().clone(), access.clone());
            state
                .subscribers
                .get(access.device_id())
                .map(|subscribers| subscribers.values().cloned().collect())
                .unwrap_or_default()
        };
        for target in targets {
            target.send(SessionGenerationEvent::Ready(access.clone()));
        }
    }

    /// Idempotent, and a no-op for a generation that was never published (a creation that failed
    /// or was cancelled before it reached ready).
    pub(crate) fn end(&self, device_id: &DeviceId, session_id: &str, generation: u64) {
        let targets: Vec<EventSender<SessionGenerationEvent>> = {
            let mut state = lock(&self.state);
            let matches = state
                .live
                .get(device_id)
                .is_some_and(|live| live.session_id() == session_id && live.generation() == generation);
            if !matches {
                return;
            }
            state.live.remove(device_id);
            state
                .subscribers
                .get(device_id)
                .map(|subscribers| subscribers.values().cloned().collect())
                .unwrap_or_default()
        };
        for target in targets {
            target.send(SessionGenerationEvent::Ending { session_id: session_id.to_owned(), generation });
        }
    }

    /// Subscribers of `device_id` right now: the companions `session probe` lists.
    pub(crate) fn companion_count(&self, device_id: &DeviceId) -> usize {
        lock(&self.state).subscribers.get(device_id).map_or(0, HashMap::len)
    }

    /// The Runtime is closing: every stream ends.
    pub(crate) fn finish(&self) {
        let senders: Vec<EventSender<SessionGenerationEvent>> = {
            let mut state = lock(&self.state);
            state.finished = true;
            state.live.clear();
            state.subscribers.drain().flat_map(|(_, subscribers)| subscribers.into_values()).collect()
        };
        for sender in senders {
            sender.finish();
        }
    }
}
