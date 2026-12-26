//! The live events of each traffic, for the streams that follow it: a bounded queue per stream,
//! and a bounded record of the traffic's recent events that a stream opened late replays first
//! and that flow queries read after the traffic stops.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tokio::sync::Notify;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use uuid::Uuid;

use crate::support::swift_json;
use crate::tools::network_event_models::NetworkEvent;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Why a network event stream ended, as its `network.events.closed` says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NetworkEventStreamCloseReason {
    ClientRequest,
    Disconnected,
    Cancelled,
    TrafficStopped,
    DaemonShutdown,
    Invalidated,
}

impl NetworkEventStreamCloseReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ClientRequest => "clientRequest",
            Self::Disconnected => "disconnected",
            Self::Cancelled => "cancelled",
            Self::TrafficStopped => "trafficStopped",
            Self::DaemonShutdown => "daemonShutdown",
            Self::Invalidated => "invalidated",
        }
    }
}

/// What a stream reads next: an event, how many it lost since the last read, or its end. An event
/// is shared by every stream that reads it and by the traffic's record.
#[derive(Debug, Clone, PartialEq)]
pub enum NetworkEventDelivery {
    Event(Arc<NetworkEvent>),
    Dropped(i64),
    Closed(NetworkEventStreamCloseReason),
}

struct Buffered {
    delivery: NetworkEventDelivery,
    byte_count: usize,
}

struct SubscriberState {
    maximum_events: usize,
    maximum_bytes: usize,
    buffered: VecDeque<Buffered>,
    buffered_bytes: usize,
    dropped_count: i64,
    terminal: Option<NetworkEventStreamCloseReason>,
    finished: bool,
    /// The reader waits for its next delivery.
    waiting: bool,
    /// The delivery handed to the waiting reader: it no longer counts against the bounds.
    handed_off: Option<NetworkEventDelivery>,
}

impl SubscriberState {
    /// The next delivery in order: the loss first, then the events, then the end.
    fn take_next(&mut self) -> Option<NetworkEventDelivery> {
        if self.dropped_count > 0 {
            let count = std::mem::take(&mut self.dropped_count);
            return Some(NetworkEventDelivery::Dropped(count));
        }
        if let Some(first) = self.buffered.pop_front() {
            self.buffered_bytes -= first.byte_count;
            return Some(first.delivery);
        }
        let terminal = self.terminal.take()?;
        self.finished = true;
        Some(NetworkEventDelivery::Closed(terminal))
    }

    /// Hands the waiting reader what is ready for it; true when the reader has to be woken.
    fn resume_waiter_if_possible(&mut self) -> bool {
        if !self.waiting {
            return false;
        }
        let Some(delivery) = self.take_next() else { return false };
        self.waiting = false;
        self.handed_off = Some(delivery);
        true
    }
}

/// One stream's queue. A reader that keeps up gets every event; one that falls behind loses the
/// oldest first and reads how many it lost before the events that follow.
pub struct NetworkEventSubscriber {
    state: Mutex<SubscriberState>,
    changed: Notify,
}

impl NetworkEventSubscriber {
    /// `replay` is queued before any live event: the traffic's retained events, so a stream opened
    /// after requests went through still sees them. The bounds grow by the replay, so the live
    /// headroom stays what was configured; past it the oldest drop as usual.
    fn new(maximum_events: usize, maximum_bytes: usize, replay: &VecDeque<(Arc<NetworkEvent>, usize)>) -> Self {
        let replay_bytes: usize = replay.iter().map(|(_, byte_count)| byte_count).sum();
        let buffered = replay
            .iter()
            .map(|(event, byte_count)| Buffered {
                delivery: NetworkEventDelivery::Event(event.clone()),
                byte_count: *byte_count,
            })
            .collect();
        Self {
            state: Mutex::new(SubscriberState {
                maximum_events: maximum_events + replay.len(),
                maximum_bytes: maximum_bytes + replay_bytes,
                buffered,
                buffered_bytes: replay_bytes,
                dropped_count: 0,
                terminal: None,
                finished: false,
                waiting: false,
                handed_off: None,
            }),
            changed: Notify::new(),
        }
    }

    fn state(&self) -> MutexGuard<'_, SubscriberState> {
        lock(&self.state)
    }

    fn enqueue(&self, event: &Arc<NetworkEvent>, byte_count: usize) {
        let mut state = self.state();
        if state.terminal.is_some() {
            return;
        }
        if byte_count > state.maximum_bytes {
            state.dropped_count = state.dropped_count.saturating_add(1);
            self.resume(&mut state);
            return;
        }
        if state.waiting && state.buffered.is_empty() && state.dropped_count == 0 {
            state.waiting = false;
            state.handed_off = Some(NetworkEventDelivery::Event(event.clone()));
            self.changed.notify_one();
            return;
        }
        while state.buffered.len() >= state.maximum_events || state.buffered_bytes + byte_count > state.maximum_bytes {
            let Some(removed) = state.buffered.pop_front() else {
                state.dropped_count = state.dropped_count.saturating_add(1);
                self.resume(&mut state);
                return;
            };
            state.buffered_bytes -= removed.byte_count;
            if matches!(removed.delivery, NetworkEventDelivery::Event(_)) {
                state.dropped_count = state.dropped_count.saturating_add(1);
            }
        }
        state.buffered.push_back(Buffered { delivery: NetworkEventDelivery::Event(event.clone()), byte_count });
        state.buffered_bytes += byte_count;
        self.resume(&mut state);
    }

    fn report_dropped(&self, count: i64) {
        let mut state = self.state();
        if state.terminal.is_some() || count <= 0 {
            return;
        }
        state.dropped_count = state.dropped_count.saturating_add(count);
        self.resume(&mut state);
    }

    /// Ends the stream after what it already holds. The first reason wins.
    fn close(&self, reason: NetworkEventStreamCloseReason) {
        let mut state = self.state();
        if state.terminal.is_some() {
            return;
        }
        state.terminal = Some(reason);
        self.resume(&mut state);
    }

    fn resume(&self, state: &mut SubscriberState) {
        if state.resume_waiter_if_possible() {
            self.changed.notify_one();
        }
    }

    /// The next delivery, waiting for one; `None` after the end was read. One reader at a time.
    pub async fn next(&self) -> Option<NetworkEventDelivery> {
        loop {
            let changed = self.changed.notified();
            tokio::pin!(changed);
            {
                let mut state = self.state();
                if let Some(delivery) = state.handed_off.take() {
                    return Some(delivery);
                }
                if let Some(delivery) = state.take_next() {
                    return Some(delivery);
                }
                if state.finished {
                    return None;
                }
                state.waiting = true;
                // Registered before the lock goes, so no hand-off is missed.
                changed.as_mut().enable();
            }
            changed.await;
        }
    }
}

/// A stream's place in a traffic.
#[derive(Clone)]
pub struct NetworkEventSubscription {
    pub id: Uuid,
    pub device_id: DeviceId,
    pub traffic_id: String,
    pub subscriber: Arc<NetworkEventSubscriber>,
}

/// A traffic's retained events, as flow queries read them.
#[derive(Debug, Clone, PartialEq)]
pub struct NetworkEventRetention {
    pub events: Vec<NetworkEvent>,
    pub dropped_count: i64,
    pub active: bool,
}

/// How much each stream queues and each traffic retains.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NetworkEventBrokerLimits {
    pub maximum_events_per_subscriber: usize,
    pub maximum_bytes_per_subscriber: usize,
    pub maximum_retained_events: usize,
    pub maximum_retained_bytes: usize,
}

impl Default for NetworkEventBrokerLimits {
    fn default() -> Self {
        Self {
            maximum_events_per_subscriber: 256,
            maximum_bytes_per_subscriber: 4 * 1_024 * 1_024,
            maximum_retained_events: 512,
            maximum_retained_bytes: 4 * 1_024 * 1_024,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
struct TrafficKey {
    device_id: DeviceId,
    traffic_id: String,
}

struct Traffic {
    subscribers: HashMap<Uuid, Arc<NetworkEventSubscriber>>,
    retained_events: VecDeque<(Arc<NetworkEvent>, usize)>,
    retained_bytes: usize,
    dropped_retained_events: i64,
    active: bool,
}

impl Traffic {
    fn new() -> Self {
        Self {
            subscribers: HashMap::new(),
            retained_events: VecDeque::new(),
            retained_bytes: 0,
            dropped_retained_events: 0,
            active: true,
        }
    }
}

/// Every traffic's events, keyed by device and traffic id: the same traffic id on two devices
/// never crosses.
pub struct NetworkEventBroker {
    limits: NetworkEventBrokerLimits,
    traffic_by_key: Mutex<BTreeMap<TrafficKey, Traffic>>,
}

impl Default for NetworkEventBroker {
    fn default() -> Self {
        Self { limits: NetworkEventBrokerLimits::default(), traffic_by_key: Mutex::new(BTreeMap::new()) }
    }
}

impl NetworkEventBroker {
    pub fn new() -> Self {
        Self::default()
    }

    /// Every limit must be at least one.
    pub fn with_limits(limits: NetworkEventBrokerLimits) -> TrailResult<Self> {
        let NetworkEventBrokerLimits {
            maximum_events_per_subscriber,
            maximum_bytes_per_subscriber,
            maximum_retained_events,
            maximum_retained_bytes,
        } = limits;
        if [
            maximum_events_per_subscriber,
            maximum_bytes_per_subscriber,
            maximum_retained_events,
            maximum_retained_bytes,
        ]
        .contains(&0)
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Network event broker limits must be positive.",
            ));
        }
        Ok(Self { limits, traffic_by_key: Mutex::new(BTreeMap::new()) })
    }

    fn traffic(&self) -> MutexGuard<'_, BTreeMap<TrafficKey, Traffic>> {
        lock(&self.traffic_by_key)
    }

    /// Starts a traffic afresh: no streams and nothing retained.
    pub fn activate(&self, device_id: &DeviceId, traffic_id: &str) -> TrailResult<()> {
        if traffic_id.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network traffic ID must not be empty."));
        }
        self.traffic().insert(key(device_id, traffic_id), Traffic::new());
        Ok(())
    }

    /// A stream of an active traffic, which first reads the events the traffic retains.
    pub fn subscribe(&self, device_id: &DeviceId, traffic_id: &str) -> TrailResult<NetworkEventSubscription> {
        let mut traffic_by_key = self.traffic();
        let Some(traffic) = traffic_by_key.get_mut(&key(device_id, traffic_id)).filter(|traffic| traffic.active) else {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "The Network traffic is not active.")
                .detail("reason", "not_listed")
                .detail("trafficId", traffic_id));
        };
        let id = Uuid::new_v4();
        // The replay is read and the stream registered under one lock, so no event is lost or
        // delivered twice between the retained events and the live ones.
        let subscriber = Arc::new(NetworkEventSubscriber::new(
            self.limits.maximum_events_per_subscriber,
            self.limits.maximum_bytes_per_subscriber,
            &traffic.retained_events,
        ));
        traffic.subscribers.insert(id, subscriber.clone());
        Ok(NetworkEventSubscription { id, device_id: device_id.clone(), traffic_id: traffic_id.to_owned(), subscriber })
    }

    pub fn unsubscribe(&self, subscription: &NetworkEventSubscription, reason: NetworkEventStreamCloseReason) {
        let key = key(&subscription.device_id, &subscription.traffic_id);
        if let Some(traffic) = self.traffic().get_mut(&key) {
            traffic.subscribers.remove(&subscription.id);
        }
        subscription.subscriber.close(reason);
    }

    /// Retains `event` and hands it to every stream of the traffic; nothing when the traffic is not
    /// active. An event larger than the whole record is counted as lost to it.
    pub fn publish(&self, event: &NetworkEvent, device_id: &DeviceId, traffic_id: &str) -> TrailResult<()> {
        let mut traffic_by_key = self.traffic();
        let Some(traffic) = traffic_by_key.get_mut(&key(device_id, traffic_id)).filter(|traffic| traffic.active) else {
            return Ok(());
        };
        let event = Arc::new(event.clone());
        let byte_count = swift_json::encoded_len(&*event)
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The daemon could not encode a Network event."))?;
        if byte_count <= self.limits.maximum_retained_bytes {
            while traffic.retained_events.len() >= self.limits.maximum_retained_events
                || traffic.retained_bytes + byte_count > self.limits.maximum_retained_bytes
            {
                let Some((_, removed_bytes)) = traffic.retained_events.pop_front() else { break };
                traffic.retained_bytes -= removed_bytes;
                traffic.dropped_retained_events = traffic.dropped_retained_events.saturating_add(1);
            }
            traffic.retained_events.push_back((event.clone(), byte_count));
            traffic.retained_bytes += byte_count;
        } else {
            traffic.dropped_retained_events = traffic.dropped_retained_events.saturating_add(1);
        }
        for subscriber in traffic.subscribers.values() {
            subscriber.enqueue(&event, byte_count);
        }
        Ok(())
    }

    /// Events the traffic lost before they reached the broker: every stream reads the count.
    pub fn publish_dropped(&self, count: i64, device_id: &DeviceId, traffic_id: &str) {
        if count <= 0 {
            return;
        }
        let mut traffic_by_key = self.traffic();
        let Some(traffic) = traffic_by_key.get_mut(&key(device_id, traffic_id)) else { return };
        traffic.dropped_retained_events = traffic.dropped_retained_events.saturating_add(count);
        for subscriber in traffic.subscribers.values() {
            subscriber.report_dropped(count);
        }
    }

    /// Ends every stream of the traffic; what it retains stays readable.
    pub fn close_traffic(&self, device_id: &DeviceId, traffic_id: &str, reason: NetworkEventStreamCloseReason) {
        let subscribers = {
            let mut traffic_by_key = self.traffic();
            let Some(traffic) = traffic_by_key.get_mut(&key(device_id, traffic_id)) else { return };
            traffic.active = false;
            std::mem::take(&mut traffic.subscribers)
        };
        for subscriber in subscribers.values() {
            subscriber.close(reason);
        }
    }

    /// The device that owns a traffic. A traffic id identifies its device, so callers that only
    /// hold the traffic id (a flow query, a body read) need not name the device.
    pub fn device_id_owning_traffic(&self, traffic_id: &str) -> TrailResult<DeviceId> {
        let owners: Vec<DeviceId> =
            self.traffic().keys().filter(|key| key.traffic_id == traffic_id).map(|key| key.device_id.clone()).collect();
        match owners.as_slice() {
            [owner] => Ok(owner.clone()),
            [] => Err(TrailError::new(TrailErrorCode::TargetNotFound, "The Network traffic has no retained flows.")
                .detail("reason", "not_listed")
                .detail("trafficId", traffic_id)),
            _ => {
                let mut error = TrailError::new(
                    TrailErrorCode::DeviceAmbiguous,
                    "More than one device retains this traffic id; pass the device.",
                )
                .detail("trafficId", traffic_id);
                for owner in &owners {
                    error = error.detail("candidate", owner.as_str());
                }
                Err(error)
            }
        }
    }

    pub fn retained(&self, device_id: &DeviceId, traffic_id: &str) -> TrailResult<NetworkEventRetention> {
        let traffic_by_key = self.traffic();
        let Some(traffic) = traffic_by_key.get(&key(device_id, traffic_id)) else {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "The Network traffic has no retained flows.")
                .detail("reason", "not_listed")
                .detail("trafficId", traffic_id));
        };
        Ok(NetworkEventRetention {
            events: traffic.retained_events.iter().map(|(event, _)| NetworkEvent::clone(event)).collect(),
            dropped_count: traffic.dropped_retained_events,
            active: traffic.active,
        })
    }

    /// Forgets every traffic and ends every stream.
    pub fn shutdown(&self) {
        let active = std::mem::take(&mut *self.traffic());
        for traffic in active.values() {
            for subscriber in traffic.subscribers.values() {
                subscriber.close(NetworkEventStreamCloseReason::DaemonShutdown);
            }
        }
    }
}

fn key(device_id: &DeviceId, traffic_id: &str) -> TrafficKey {
    TrafficKey { device_id: device_id.clone(), traffic_id: traffic_id.to_owned() }
}
