//! One bounded, ordered bridge from the proxy's connections into the traffic broker.

use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};

use tokio::sync::oneshot;
use trail_logging::{Area, LogValue, Logger};

use crate::network::network_body_capture::NetworkProxyObservation;
use crate::network::network_traffic_artifact_store::NetworkTrafficArtifactStore;
use crate::support::{blocking, swift_json};
use crate::tools::network_event_models::NetworkEvent;

static LOG: Logger = Logger::new(Area::Daemon, "network-traffic.events");

/// Where the pump delivers each event, in ingress order.
pub type NetworkProxyEventSink = Arc<dyn Fn(NetworkEvent) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;
/// Where the pump reports how many events it could not deliver.
pub type NetworkProxyDroppedEventSink = Arc<dyn Fn(usize) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;
/// How a connection hands an observation to the pump; it never waits.
pub type NetworkProxyEventOffer = Arc<dyn Fn(NetworkProxyObservation) + Send + Sync>;

/// One bounded, ordered bridge from the proxy's connections into the async traffic broker.
///
/// A connection offers an observation without waiting. Past the event or byte budget the oldest
/// buffered observations are dropped, and the drain reports the count before the next event.
/// Each event is first persisted to the traffic's artifact store when there is one.
pub struct NetworkProxyEventPump {
    queue: Arc<NetworkProxyEventQueue>,
    task: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl NetworkProxyEventPump {
    pub const DEFAULT_MAXIMUM_EVENTS: usize = 256;
    pub const DEFAULT_MAXIMUM_BYTES: usize = 16 * 1_024 * 1_024;

    /// Starts the drain on the current Tokio runtime. Both bounds are at least one.
    pub fn new(
        maximum_events: usize,
        maximum_bytes: usize,
        artifact_store: Option<Arc<NetworkTrafficArtifactStore>>,
        event_sink: NetworkProxyEventSink,
        dropped_sink: NetworkProxyDroppedEventSink,
    ) -> Self {
        let queue = Arc::new(NetworkProxyEventQueue::new(maximum_events.max(1), maximum_bytes.max(1)));
        let drain = queue.clone();
        let task = tokio::spawn(async move {
            while let Some(delivery) = drain.next().await {
                match delivery {
                    Delivery::Event(observation) => {
                        let event = match &artifact_store {
                            Some(artifact_store) => Self::persisted(artifact_store, observation, &dropped_sink).await,
                            None => observation.event,
                        };
                        event_sink(event).await;
                    }
                    Delivery::Dropped(count) => dropped_sink(count).await,
                }
            }
        });
        Self { queue, task: tokio::sync::Mutex::new(Some(task)) }
    }

    async fn persisted(
        artifact_store: &Arc<NetworkTrafficArtifactStore>,
        observation: NetworkProxyObservation,
        dropped_sink: &NetworkProxyDroppedEventSink,
    ) -> NetworkEvent {
        let store = artifact_store.clone();
        let fallback = observation.event.clone();
        let error_type = match blocking(move || store.persist(&observation)).await {
            Ok(Ok(event)) => return event,
            Ok(Err(error)) => LogValue::error_type(&error),
            Err(interrupted) => LogValue::error_type(&interrupted),
        };
        LOG.debug(
            "Network traffic artifact persistence failed",
            &[
                ("traffic", LogValue::id(&artifact_store.traffic_id)),
                ("flow", LogValue::id(&fallback.flow_id)),
                ("error.type", error_type),
            ],
        );
        dropped_sink(1).await;
        fallback
    }

    pub fn offer_event(&self, event: NetworkEvent) {
        self.queue.offer(NetworkProxyObservation::from(event));
    }

    pub fn offer(&self, observation: NetworkProxyObservation) {
        self.queue.offer(observation);
    }

    /// The offer function the proxy's connections hold.
    pub fn offer_function(&self) -> NetworkProxyEventOffer {
        let queue = self.queue.clone();
        Arc::new(move |observation| queue.offer(observation))
    }

    /// Stops accepting observations and returns once every accepted one was delivered.
    pub async fn finish(&self) {
        self.queue.finish();
        let task = self.task.lock().await.take();
        if let Some(task) = task
            && let Err(error) = task.await
            && error.is_panic()
        {
            std::panic::resume_unwind(error.into_panic());
        }
    }
}

impl Drop for NetworkProxyEventPump {
    fn drop(&mut self) {
        // The drain delivers what was accepted, then ends.
        self.queue.finish();
    }
}

// One lives at a time, on its way out of the queue: boxing would allocate for every event.
#[allow(clippy::large_enum_variant)]
enum Delivery {
    Event(NetworkProxyObservation),
    Dropped(usize),
}

struct Buffered {
    observation: NetworkProxyObservation,
    byte_count: usize,
}

#[derive(Default)]
struct QueueState {
    buffered: VecDeque<Buffered>,
    buffered_bytes: usize,
    dropped_count: usize,
    waiter: Option<oneshot::Sender<Option<Delivery>>>,
    finishing: bool,
}

struct NetworkProxyEventQueue {
    maximum_events: usize,
    maximum_bytes: usize,
    state: Mutex<QueueState>,
}

type Handoff = (oneshot::Sender<Option<Delivery>>, Option<Delivery>);

impl NetworkProxyEventQueue {
    fn new(maximum_events: usize, maximum_bytes: usize) -> Self {
        Self { maximum_events, maximum_bytes, state: Mutex::new(QueueState::default()) }
    }

    fn lock(&self) -> MutexGuard<'_, QueueState> {
        // Every critical section leaves the queue whole, so a panic elsewhere cannot corrupt it.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn offer(&self, observation: NetworkProxyObservation) {
        let byte_count = match swift_json::encoded_len(&observation.event) {
            Ok(event_byte_count) => {
                event_byte_count.saturating_add(observation.captured_body.as_ref().map_or(0, |body| body.data.len()))
            }
            Err(error) => {
                LOG.debug(
                    "Network proxy event size could not be measured",
                    &[("error.type", LogValue::error_type(&error))],
                );
                self.record_dropped_event();
                return;
            }
        };

        let handoff = {
            let mut state = self.lock();
            if state.finishing {
                None
            } else if state.waiter.is_some() && state.buffered.is_empty() && state.dropped_count == 0 {
                state.waiter.take().map(|waiter| (waiter, Some(Delivery::Event(observation))))
            } else if byte_count > self.maximum_bytes {
                state.dropped_count = state.dropped_count.saturating_add(1);
                Self::take_ready_waiter(&mut state)
            } else {
                let mut overflowed = false;
                while state.buffered.len() >= self.maximum_events
                    || state.buffered_bytes + byte_count > self.maximum_bytes
                {
                    let Some(removed) = state.buffered.pop_front() else {
                        overflowed = true;
                        break;
                    };
                    state.buffered_bytes -= removed.byte_count;
                    state.dropped_count = state.dropped_count.saturating_add(1);
                }
                if overflowed {
                    state.dropped_count = state.dropped_count.saturating_add(1);
                } else {
                    state.buffered.push_back(Buffered { observation, byte_count });
                    state.buffered_bytes += byte_count;
                }
                Self::take_ready_waiter(&mut state)
            }
        };
        Self::hand_off(handoff);
    }

    async fn next(&self) -> Option<Delivery> {
        let receiver = {
            let mut state = self.lock();
            if state.dropped_count > 0 {
                let count = std::mem::take(&mut state.dropped_count);
                return Some(Delivery::Dropped(count));
            }
            if let Some(first) = state.buffered.pop_front() {
                state.buffered_bytes -= first.byte_count;
                return Some(Delivery::Event(first.observation));
            }
            if state.finishing {
                return None;
            }
            // Only the pump's own task drains, so at most one waiter is ever parked.
            let (sender, receiver) = oneshot::channel();
            state.waiter = Some(sender);
            receiver
        };
        // The sender is always used or dropped by `finish`; a dropped one means finished.
        receiver.await.unwrap_or(None)
    }

    fn finish(&self) {
        let handoff = {
            let mut state = self.lock();
            if state.finishing {
                None
            } else {
                state.finishing = true;
                state.waiter.take().map(|waiter| {
                    if state.dropped_count > 0 {
                        let count = std::mem::take(&mut state.dropped_count);
                        (waiter, Some(Delivery::Dropped(count)))
                    } else if let Some(first) = state.buffered.pop_front() {
                        state.buffered_bytes -= first.byte_count;
                        (waiter, Some(Delivery::Event(first.observation)))
                    } else {
                        (waiter, None)
                    }
                })
            }
        };
        Self::hand_off(handoff);
    }

    fn take_ready_waiter(state: &mut QueueState) -> Option<Handoff> {
        state.waiter.as_ref()?;
        if state.dropped_count > 0 {
            let waiter = state.waiter.take()?;
            let count = std::mem::take(&mut state.dropped_count);
            return Some((waiter, Some(Delivery::Dropped(count))));
        }
        let first = state.buffered.pop_front()?;
        let waiter = state.waiter.take()?;
        state.buffered_bytes -= first.byte_count;
        Some((waiter, Some(Delivery::Event(first.observation))))
    }

    fn record_dropped_event(&self) {
        let handoff = {
            let mut state = self.lock();
            if state.finishing {
                None
            } else {
                state.dropped_count = state.dropped_count.saturating_add(1);
                Self::take_ready_waiter(&mut state)
            }
        };
        Self::hand_off(handoff);
    }

    fn hand_off(handoff: Option<Handoff>) {
        if let Some((waiter, delivery)) = handoff
            && waiter.send(delivery).is_err()
        {
            LOG.debug("Network proxy event drain ended before a delivery", &[]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::network_event_models::NetworkHeaders;
    use tokio::sync::Notify;

    #[derive(Debug, Clone, PartialEq, Eq)]
    enum PumpDelivery {
        Event(String),
        Dropped(usize),
    }

    #[derive(Default)]
    struct Recorder(Mutex<Vec<PumpDelivery>>);

    impl Recorder {
        fn record(&self, delivery: PumpDelivery) {
            self.0.lock().unwrap().push(delivery);
        }

        fn deliveries(&self) -> Vec<PumpDelivery> {
            self.0.lock().unwrap().clone()
        }
    }

    #[derive(Default)]
    struct Gate {
        arrived: Notify,
        release: Notify,
    }

    fn event(index: u64) -> NetworkEvent {
        let headers: NetworkHeaders = [("accept".to_owned(), vec!["application/json".to_owned()])].into();
        NetworkEvent::request(
            format!("flow-{index}"),
            format!("2026-08-02T12:00:0{index}Z"),
            Some(index),
            "GET",
            format!("https://example.test/{index}"),
            headers,
            None,
        )
        .unwrap()
    }

    fn sinks(
        recorder: &Arc<Recorder>,
        gate: Option<(Arc<Gate>, &'static str)>,
    ) -> (NetworkProxyEventSink, NetworkProxyDroppedEventSink) {
        let events = recorder.clone();
        let drops = recorder.clone();
        let event_sink: NetworkProxyEventSink = Arc::new(move |event: NetworkEvent| {
            let events = events.clone();
            let gate = gate.clone();
            Box::pin(async move {
                events.record(PumpDelivery::Event(event.flow_id.clone()));
                if let Some((gate, flow)) = gate
                    && event.flow_id == flow
                {
                    gate.arrived.notify_one();
                    gate.release.notified().await;
                }
            })
        });
        let dropped_sink: NetworkProxyDroppedEventSink = Arc::new(move |count| {
            let drops = drops.clone();
            Box::pin(async move { drops.record(PumpDelivery::Dropped(count)) })
        });
        (event_sink, dropped_sink)
    }

    #[tokio::test]
    async fn events_preserve_ingress_order() {
        let recorder = Arc::new(Recorder::default());
        let (event_sink, dropped_sink) = sinks(&recorder, None);
        let pump = NetworkProxyEventPump::new(256, 16 * 1_024 * 1_024, None, event_sink, dropped_sink);
        pump.offer_event(event(1));
        pump.offer_event(event(2));
        pump.offer_event(event(3));
        pump.finish().await;
        assert_eq!(
            recorder.deliveries(),
            [
                PumpDelivery::Event("flow-1".into()),
                PumpDelivery::Event("flow-2".into()),
                PumpDelivery::Event("flow-3".into()),
            ]
        );
    }

    #[tokio::test]
    async fn bounded_overflow_emits_an_explicit_drop_before_retained_events() {
        let recorder = Arc::new(Recorder::default());
        let gate = Arc::new(Gate::default());
        let (event_sink, dropped_sink) = sinks(&recorder, Some((gate.clone(), "flow-1")));
        let pump = NetworkProxyEventPump::new(2, 1_024 * 1_024, None, event_sink, dropped_sink);
        pump.offer_event(event(1));
        gate.arrived.notified().await;
        pump.offer_event(event(2));
        pump.offer_event(event(3));
        pump.offer_event(event(4));
        gate.release.notify_one();
        pump.finish().await;
        assert_eq!(
            recorder.deliveries(),
            [
                PumpDelivery::Event("flow-1".into()),
                PumpDelivery::Dropped(1),
                PumpDelivery::Event("flow-3".into()),
                PumpDelivery::Event("flow-4".into()),
            ]
        );
    }

    #[tokio::test]
    async fn finish_returns_only_after_an_accepted_event_finishes_draining() {
        let recorder = Arc::new(Recorder::default());
        let gate = Arc::new(Gate::default());
        let arrived = gate.clone();
        let events = recorder.clone();
        let event_sink: NetworkProxyEventSink = Arc::new(move |event: NetworkEvent| {
            let gate = arrived.clone();
            let events = events.clone();
            Box::pin(async move {
                gate.arrived.notify_one();
                gate.release.notified().await;
                events.record(PumpDelivery::Event(event.flow_id.clone()));
            })
        });
        let drops = recorder.clone();
        let dropped_sink: NetworkProxyDroppedEventSink = Arc::new(move |count| {
            let drops = drops.clone();
            Box::pin(async move { drops.record(PumpDelivery::Dropped(count)) })
        });
        let pump = Arc::new(NetworkProxyEventPump::new(256, 16 * 1_024 * 1_024, None, event_sink, dropped_sink));
        pump.offer_event(event(1));
        gate.arrived.notified().await;

        let finishing_pump = pump.clone();
        let finishing = tokio::spawn(async move { finishing_pump.finish().await });
        tokio::task::yield_now().await;
        assert!(!finishing.is_finished());

        gate.release.notify_one();
        finishing.await.unwrap();
        assert_eq!(recorder.deliveries(), [PumpDelivery::Event("flow-1".into())]);
    }

    #[tokio::test]
    async fn an_oversized_observation_is_dropped_unless_it_can_go_straight_to_a_waiting_drain() {
        let recorder = Arc::new(Recorder::default());
        let gate = Arc::new(Gate::default());
        let (event_sink, dropped_sink) = sinks(&recorder, Some((gate.clone(), "flow-1")));
        let pump = NetworkProxyEventPump::new(8, 64, None, event_sink, dropped_sink);
        // The drain parks first, so the oversized first event goes straight to it.
        tokio::task::yield_now().await;
        pump.offer_event(event(1));
        gate.arrived.notified().await;
        pump.offer_event(event(2));
        gate.release.notify_one();
        pump.finish().await;
        assert_eq!(recorder.deliveries(), [PumpDelivery::Event("flow-1".into()), PumpDelivery::Dropped(1)]);
    }
}
