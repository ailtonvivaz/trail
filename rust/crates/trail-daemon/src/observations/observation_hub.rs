//! One shared source per observation key, however many subscribers it has: started by the first,
//! kept a short while after the last leaves so a quick return reuses it, and stopped at shutdown.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode};
use trail_daemon_application::DaemonFeature;
use trail_logging::{Area, LogValue, Logger};
use trail_stream::ObservationTopicClass;

use super::{
    ObservationEmitter, ObservationEndReason, ObservationFeed, ObservationInventoryEntry, ObservationKey,
    ObservationMailbox, ObservationMailboxPolicy, ObservationMessage, ObservationMessages, ObservationResume,
    ObservationSubscription, SharedObservation,
};
use crate::locking::locked;
use crate::wire::ObservationFailure;

static LOG: Logger = Logger::new(Area::Daemon, "observations");

/// Makes the feed of a new shared observation.
pub type ObservationFeedMaker = Box<
    dyn FnOnce() -> Pin<Box<dyn Future<Output = Result<Arc<dyn ObservationFeed>, ObservationFailure>> + Send>> + Send,
>;

struct HubState {
    observations: HashMap<ObservationKey, Arc<SharedObservation>>,
    started_sources: u64,
    last_subscriber_id: u64,
    last_linger_token: u64,
    last_revision: u64,
    is_shut_down: bool,
}

struct HubInner {
    daemon_boot_id: String,
    linger: Duration,
    flow_ring_capacity: usize,
    flow_subscriber_capacity: usize,
    clock: SharedClock,
    state: Mutex<HubState>,
}

/// The daemon's observations.
#[derive(Clone)]
pub struct ObservationHub {
    inner: Arc<HubInner>,
}

/// Closes one subscription; closing twice does nothing.
#[derive(Clone)]
pub struct ObservationSubscriptionCloser {
    mailbox: Arc<ObservationMailbox>,
    hub: Weak<HubInner>,
    key: ObservationKey,
    generation: u64,
    subscriber_id: u64,
}

impl ObservationSubscriptionCloser {
    pub fn close(&self) {
        self.mailbox.finish();
        if let Some(hub) = self.hub.upgrade() {
            HubInner::leave(&hub, &self.key, self.generation, self.subscriber_id);
        }
    }
}

impl ObservationHub {
    pub const DEFAULT_LINGER: Duration = Duration::from_secs(2);
    pub const DEFAULT_FLOW_RING_CAPACITY: usize = 256;
    pub const DEFAULT_FLOW_SUBSCRIBER_CAPACITY: usize = 256;

    pub fn new(daemon_boot_id: impl Into<String>, clock: SharedClock) -> Self {
        Self::with_limits(
            daemon_boot_id,
            clock,
            Self::DEFAULT_LINGER,
            Self::DEFAULT_FLOW_RING_CAPACITY,
            Self::DEFAULT_FLOW_SUBSCRIBER_CAPACITY,
        )
    }

    pub fn with_limits(
        daemon_boot_id: impl Into<String>,
        clock: SharedClock,
        linger: Duration,
        flow_ring_capacity: usize,
        flow_subscriber_capacity: usize,
    ) -> Self {
        Self {
            inner: Arc::new(HubInner {
                daemon_boot_id: daemon_boot_id.into(),
                linger,
                flow_ring_capacity,
                flow_subscriber_capacity,
                clock,
                state: Mutex::new(HubState {
                    observations: HashMap::new(),
                    started_sources: 0,
                    last_subscriber_id: 0,
                    last_linger_token: 0,
                    last_revision: revision_seed(),
                    is_shut_down: false,
                }),
            }),
        }
    }

    /// Joins the shared observation of `key`, starting it with `make_feed` when there is none. A
    /// state topic answers once it has a value.
    pub async fn subscribe(
        &self,
        key: ObservationKey,
        topic_class: ObservationTopicClass,
        resume: Option<ObservationResume>,
        make_feed: ObservationFeedMaker,
    ) -> Result<ObservationSubscription, TrailError> {
        let inner = &self.inner;
        let (shared, subscriber_id, first_value) = {
            let mut state = locked(&inner.state);
            if state.is_shut_down {
                return Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down.")
                    .retryable(true)
                    .detail("topic", &key.topic));
            }
            let shared = HubInner::join(inner, &mut state, &key, topic_class, make_feed)?;
            state.last_subscriber_id += 1;
            let subscriber_id = state.last_subscriber_id;
            let mut shared_state = locked(&shared.state);
            shared_state.attaching.insert(subscriber_id);
            let first_value = if topic_class == ObservationTopicClass::State
                && !shared_state.has_body()
                && shared_state.terminal.is_none()
            {
                let (sender, receiver) = oneshot::channel();
                shared_state.first_value_waiters.insert(subscriber_id, sender);
                Some(receiver)
            } else {
                None
            };
            drop(shared_state);
            (shared, subscriber_id, first_value)
        };
        if let Some(first_value) = first_value {
            let abandon = {
                let hub = Arc::downgrade(inner);
                let key = shared.key.clone();
                let generation = shared.generation;
                OnDrop::new(move || {
                    if let Some(hub) = hub.upgrade() {
                        HubInner::abandon_first_value(&hub, &key, generation, subscriber_id);
                    }
                })
            };
            let outcome = first_value.await;
            abandon.disarm();
            match outcome {
                Ok(Ok(())) => {}
                Ok(Err(error)) => return Err(error),
                Err(_) => {
                    return Err(TrailError::new(TrailErrorCode::Cancelled, "The observation was cancelled."));
                }
            }
        }
        HubInner::attach(inner, subscriber_id, &shared, resume.as_ref())
    }

    pub fn inventory(&self) -> Vec<ObservationInventoryEntry> {
        let state = locked(&self.inner.state);
        let mut entries: Vec<ObservationInventoryEntry> = state
            .observations
            .values()
            .map(|shared| ObservationInventoryEntry {
                key: shared.key.clone(),
                topic_class: shared.topic_class,
                subscribers: locked(&shared.state).subscriber_count(),
                epoch: shared.epoch.clone(),
            })
            .collect();
        entries.sort_by(|left, right| left.epoch.cmp(&right.epoch));
        entries
    }

    /// Ends every subscription with `daemon_unavailable` and stops every source.
    pub async fn shutdown(&self) {
        let feeds = {
            let mut state = locked(&self.inner.state);
            state.is_shut_down = true;
            let stopping: Vec<Arc<SharedObservation>> = state.observations.drain().map(|(_, shared)| shared).collect();
            let mut feeds = Vec::new();
            for shared in &stopping {
                let unavailable = TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is shutting down.")
                    .retryable(true)
                    .detail("topic", &shared.key.topic);
                HubInner::terminate(
                    shared,
                    ObservationMessage::Ended { reason: ObservationEndReason::Error, error: Some(unavailable.clone()) },
                    unavailable,
                );
                if let Some(feed) = locked(&shared.state).feed_task.take() {
                    feed.abort();
                    feeds.push(feed);
                }
            }
            if !stopping.is_empty() {
                LOG.debug("Observation hub shut down", &[("observations", LogValue::public(stopping.len()))]);
            }
            feeds
        };
        for feed in feeds {
            // A feed that was cancelled has nothing to report.
            let _ = feed.await;
        }
    }
}

/// Every shared observation stops with the daemon's connections (and the Sessions its feeds read
/// through with them).
#[async_trait]
impl DaemonFeature for ObservationHub {
    async fn shutdown(&self) {
        ObservationHub::shutdown(self).await;
    }
}

impl HubInner {
    fn join(
        inner: &Arc<Self>,
        state: &mut HubState,
        key: &ObservationKey,
        topic_class: ObservationTopicClass,
        make_feed: ObservationFeedMaker,
    ) -> Result<Arc<SharedObservation>, TrailError> {
        let Some(existing) = state.observations.get(key).cloned() else {
            return Ok(Self::start(inner, state, key, topic_class, make_feed));
        };
        if existing.topic_class != topic_class {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The topic is observed as another class.")
                .detail("topic", &key.topic)
                .detail("class", existing.topic_class.as_str()));
        }
        let mut shared_state = locked(&existing.state);
        if shared_state.linger_task.is_some() {
            Self::cancel_linger(&mut shared_state);
            LOG.debug(
                "Observation reused inside its linger",
                &[("topic", LogValue::private(&key.topic)), ("epoch", LogValue::private(&existing.epoch))],
            );
        }
        drop(shared_state);
        Ok(existing)
    }

    fn start(
        inner: &Arc<Self>,
        state: &mut HubState,
        key: &ObservationKey,
        topic_class: ObservationTopicClass,
        make_feed: ObservationFeedMaker,
    ) -> Arc<SharedObservation> {
        state.started_sources += 1;
        let generation = state.started_sources;
        let shared = Arc::new(SharedObservation::new(
            key.clone(),
            topic_class,
            format!("{}.{generation}", inner.daemon_boot_id),
            generation,
            inner.flow_ring_capacity,
        ));
        state.observations.insert(key.clone(), shared.clone());
        let hub = Arc::downgrade(inner);
        let feed_key = key.clone();
        let feed = tokio::spawn(async move {
            let failure = match make_feed().await {
                Ok(feed) => {
                    let emit_hub = hub.clone();
                    let emit_key = feed_key.clone();
                    let emits_invalidations = feed.emits_invalidations();
                    let emitter = ObservationEmitter::new(move |body| {
                        let hub = emit_hub.clone();
                        let key = emit_key.clone();
                        Box::pin(async move {
                            if let Some(hub) = hub.upgrade() {
                                HubInner::publish(&hub, &key, generation, body, emits_invalidations);
                            }
                        })
                    });
                    feed.run(emitter).await.err()
                }
                Err(failure) => Some(failure),
            };
            if let Some(hub) = hub.upgrade() {
                HubInner::feed_finished(&hub, &feed_key, generation, failure);
            }
        });
        locked(&shared.state).feed_task = Some(feed);
        LOG.debug(
            "Observation source started",
            &[
                ("topic", LogValue::private(&key.topic)),
                ("device.id", LogValue::id(key.device_id.as_ref().map_or("-", |id| id.as_str()))),
                ("epoch", LogValue::private(&shared.epoch)),
            ],
        );
        shared
    }

    fn attach(
        inner: &Arc<Self>,
        subscriber_id: u64,
        shared: &Arc<SharedObservation>,
        resume: Option<&ObservationResume>,
    ) -> Result<ObservationSubscription, TrailError> {
        let mut state = locked(&inner.state);
        let mut shared_state = locked(&shared.state);
        shared_state.attaching.remove(&subscriber_id);
        let opening = match shared_state.opening(shared, resume) {
            Ok(opening) => opening,
            Err(error) => {
                drop(shared_state);
                Self::linger_if_unobserved(inner, &mut state, shared);
                return Err(error);
            }
        };
        let key = shared.key.clone();
        let generation = shared.generation;
        let hub = Arc::downgrade(inner);
        let leave_key = key.clone();
        let policy = if shared.topic_class == ObservationTopicClass::State {
            ObservationMailboxPolicy::Latest
        } else {
            ObservationMailboxPolicy::Bounded(inner.flow_subscriber_capacity)
        };
        let leave_hub = hub.clone();
        let mailbox = Arc::new(ObservationMailbox::new(policy, move || {
            if let Some(hub) = leave_hub.upgrade() {
                HubInner::leave(&hub, &leave_key, generation, subscriber_id);
            }
        }));
        if let Some(terminal) = shared_state.terminal.clone() {
            mailbox.end(terminal);
            drop(shared_state);
        } else {
            shared_state.mailboxes.insert(subscriber_id, mailbox.clone());
            let subscribers = shared_state.subscriber_count();
            drop(shared_state);
            Self::log_subscribers(shared, subscribers, "joined");
        }
        drop(state);
        let closer = ObservationSubscriptionCloser { mailbox: mailbox.clone(), hub, key, generation, subscriber_id };
        Ok(ObservationSubscription::new(opening, ObservationMessages::new(mailbox), closer))
    }

    fn abandon_first_value(inner: &Arc<Self>, key: &ObservationKey, generation: u64, subscriber_id: u64) {
        let mut state = locked(&inner.state);
        let Some(shared) = Self::current(&state, key, generation) else { return };
        let mut shared_state = locked(&shared.state);
        let Some(waiter) = shared_state.first_value_waiters.remove(&subscriber_id) else { return };
        shared_state.attaching.remove(&subscriber_id);
        drop(shared_state);
        // The subscriber is gone: nobody reads this answer.
        let _ = waiter.send(Err(TrailError::new(TrailErrorCode::Cancelled, "The observation was cancelled.")));
        Self::linger_if_unobserved(inner, &mut state, &shared);
    }

    fn leave(inner: &Arc<Self>, key: &ObservationKey, generation: u64, subscriber_id: u64) {
        let mut state = locked(&inner.state);
        let Some(shared) = Self::current(&state, key, generation) else { return };
        let mut shared_state = locked(&shared.state);
        let Some(mailbox) = shared_state.mailboxes.remove(&subscriber_id) else { return };
        let subscribers = shared_state.subscriber_count();
        drop(shared_state);
        mailbox.finish();
        Self::log_subscribers(&shared, subscribers, "left");
        Self::linger_if_unobserved(inner, &mut state, &shared);
    }

    fn log_subscribers(shared: &SharedObservation, subscribers: usize, change: &'static str) {
        LOG.debug(
            "Observation subscriber",
            &[
                ("change", LogValue::private(change)),
                ("topic", LogValue::private(&shared.key.topic)),
                ("device.id", LogValue::id(shared.key.device_id.as_ref().map_or("-", |id| id.as_str()))),
                ("subscribers", LogValue::public(subscribers)),
                ("epoch", LogValue::private(&shared.epoch)),
            ],
        );
    }

    fn linger_if_unobserved(inner: &Arc<Self>, state: &mut HubState, shared: &Arc<SharedObservation>) {
        let mut shared_state = locked(&shared.state);
        if shared_state.subscriber_count() != 0 || Self::current(state, &shared.key, shared.generation).is_none() {
            return;
        }
        Self::cancel_linger(&mut shared_state);
        state.last_linger_token += 1;
        let token = state.last_linger_token;
        let key = shared.key.clone();
        let generation = shared.generation;
        let delay = inner.linger;
        let clock = inner.clock.clone();
        let hub = Arc::downgrade(inner);
        shared_state.linger_token = Some(token);
        shared_state.linger_task = Some(tokio::spawn(async move {
            let interrupted_key = key.topic.clone();
            let interrupted = OnDrop::new(move || {
                LOG.debug(
                    "Observation linger interrupted: a subscriber came back",
                    &[("topic", LogValue::private(&interrupted_key)), ("error", LogValue::public("CancellationError"))],
                );
            });
            clock.sleep_for(delay).await;
            interrupted.disarm();
            if let Some(hub) = hub.upgrade() {
                HubInner::expire(&hub, &key, generation, token).await;
            }
        }));
    }

    fn cancel_linger(shared_state: &mut super::shared_observation::SharedObservationState) {
        if let Some(task) = shared_state.linger_task.take() {
            task.abort();
        }
        shared_state.linger_token = None;
    }

    async fn expire(inner: &Arc<Self>, key: &ObservationKey, generation: u64, token: u64) {
        let feed = {
            let mut state = locked(&inner.state);
            let Some(shared) = Self::current(&state, key, generation) else { return };
            let mut shared_state = locked(&shared.state);
            if shared_state.linger_token != Some(token) || shared_state.subscriber_count() != 0 {
                return;
            }
            state.observations.remove(key);
            // This task is the linger task: it ends here, so it is only forgotten, not aborted.
            drop(shared_state.linger_task.take());
            shared_state.linger_token = None;
            shared_state.terminal =
                Some(ObservationMessage::Ended { reason: ObservationEndReason::SourceEnded, error: None });
            LOG.debug(
                "Observation source stopped: nobody observed it through its linger",
                &[("topic", LogValue::private(&key.topic)), ("epoch", LogValue::private(&shared.epoch))],
            );
            shared_state.feed_task.take()
        };
        if let Some(feed) = feed {
            feed.abort();
            // A feed that was cancelled has nothing to report.
            let _ = feed.await;
        }
    }

    fn publish(inner: &Arc<Self>, key: &ObservationKey, generation: u64, body: Vec<u8>, emits_invalidations: bool) {
        let mut state = locked(&inner.state);
        let Some(shared) = Self::current(&state, key, generation) else { return };
        let mut shared_state = locked(&shared.state);
        match shared.topic_class {
            ObservationTopicClass::State => {
                if !emits_invalidations && !shared_state.is_new_state(&body) {
                    return;
                }
                state.last_revision += 1;
                let revision = state.last_revision;
                let message = shared_state.accept_state(body, revision, inner.clock.now());
                for mailbox in shared_state.mailboxes.values() {
                    mailbox.deliver(message.clone());
                }
                for (_, waiter) in shared_state.first_value_waiters.drain() {
                    // A waiter that gave up no longer listens.
                    let _ = waiter.send(Ok(()));
                }
            }
            ObservationTopicClass::Flow => {
                let message = ObservationMessage::Event(shared_state.accept_event(body, shared.ring_capacity()));
                for mailbox in shared_state.mailboxes.values() {
                    mailbox.deliver(message.clone());
                }
            }
        }
    }

    fn feed_finished(inner: &Arc<Self>, key: &ObservationKey, generation: u64, failure: Option<ObservationFailure>) {
        let mut state = locked(&inner.state);
        let Some(shared) = Self::current(&state, key, generation) else { return };
        state.observations.remove(key);
        // This task is the feed: it ends here, so its handle is only forgotten.
        drop(locked(&shared.state).feed_task.take());
        let failure_text = failure.as_ref().map(|failure| format!("{failure:?}"));
        let (reason, error) = ending(failure, key);
        LOG.debug(
            "Observation source ended",
            &[
                ("topic", LogValue::private(&key.topic)),
                ("epoch", LogValue::private(&shared.epoch)),
                ("reason", LogValue::public(reason.as_str())),
                ("error", LogValue::private(failure_text.as_deref().unwrap_or("-"))),
            ],
        );
        let waiter_error = error.clone().unwrap_or_else(|| {
            TrailError::new(TrailErrorCode::ObservationStale, "The observation ended before its first value.")
                .retryable(true)
                .detail("topic", &key.topic)
        });
        Self::terminate(&shared, ObservationMessage::Ended { reason, error }, waiter_error);
    }

    fn terminate(shared: &SharedObservation, terminal: ObservationMessage, waiter_error: TrailError) {
        let mut shared_state = locked(&shared.state);
        Self::cancel_linger(&mut shared_state);
        shared_state.terminal = Some(terminal.clone());
        for (_, mailbox) in shared_state.mailboxes.drain() {
            mailbox.end(terminal.clone());
        }
        let waiters: Vec<(u64, oneshot::Sender<Result<(), TrailError>>)> =
            shared_state.first_value_waiters.drain().collect();
        for (subscriber_id, waiter) in waiters {
            shared_state.attaching.remove(&subscriber_id);
            // A waiter that gave up no longer listens.
            let _ = waiter.send(Err(waiter_error.clone()));
        }
    }

    fn current(state: &HubState, key: &ObservationKey, generation: u64) -> Option<Arc<SharedObservation>> {
        state.observations.get(key).filter(|shared| shared.generation == generation).cloned()
    }
}

/// Wall-clock microseconds: revisions keep rising across daemon restarts.
fn revision_seed() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| u64::try_from(elapsed.as_micros()).unwrap_or(u64::MAX))
}

fn ending(failure: Option<ObservationFailure>, key: &ObservationKey) -> (ObservationEndReason, Option<TrailError>) {
    match failure {
        None | Some(ObservationFailure::Cancelled) => (ObservationEndReason::SourceEnded, None),
        Some(ObservationFailure::Trail(error)) => {
            let reason = if error.code == TrailErrorCode::DeviceNotFound {
                ObservationEndReason::DeviceGone
            } else {
                ObservationEndReason::Error
            };
            (reason, Some(error))
        }
        Some(ObservationFailure::Other(_)) => (
            ObservationEndReason::Error,
            Some(
                TrailError::new(TrailErrorCode::Internal, "The observation source failed.").detail("topic", &key.topic),
            ),
        ),
    }
}
