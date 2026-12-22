//! One shared source per observation key: sharing, revisions, the linger, flow offsets and
//! replay, slow subscribers, failures and shutdown.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use tokio::sync::{Notify, mpsc, oneshot};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, OnDrop, SharedClock, TrailError, TrailErrorCode};
use trail_daemon::observations::{
    ObservationEmitter, ObservationEndReason, ObservationFeed, ObservationFeedMaker, ObservationFlowEvent,
    ObservationHub, ObservationKey, ObservationMessage, ObservationOpening, ObservationResume, ObservationSubscription,
};
use trail_daemon::wire::ObservationFailure;
use trail_stream::ObservationTopicClass;

enum Command {
    Emit(Vec<u8>, oneshot::Sender<()>),
    Fail(TrailError),
}

/// Fires once and remembers it.
#[derive(Default)]
struct Signal {
    fired: Mutex<bool>,
    waiters: Notify,
}

impl Signal {
    fn fire(&self) {
        *self.fired.lock().unwrap() = true;
        self.waiters.notify_waiters();
    }

    async fn wait(&self) {
        loop {
            let notified = self.waiters.notified();
            if *self.fired.lock().unwrap() {
                return;
            }
            notified.await;
        }
    }
}

/// A feed the test drives: each `send` returns once the hub took the body.
struct ControlledFeed {
    input: mpsc::UnboundedSender<Command>,
    commands: Mutex<Option<mpsc::UnboundedReceiver<Command>>>,
    stopped: Arc<Signal>,
}

impl ControlledFeed {
    fn new() -> Arc<Self> {
        let (input, commands) = mpsc::unbounded_channel();
        Arc::new(Self { input, commands: Mutex::new(Some(commands)), stopped: Arc::default() })
    }

    async fn send(&self, body: Vec<u8>) {
        let (delivered, taken) = oneshot::channel();
        self.input.send(Command::Emit(body, delivered)).unwrap();
        taken.await.unwrap();
    }

    fn fail(&self, error: TrailError) {
        self.input.send(Command::Fail(error)).unwrap();
    }

    fn maker(self: &Arc<Self>, starts: &Arc<AtomicUsize>) -> ObservationFeedMaker {
        let feed = self.clone();
        let starts = starts.clone();
        Box::new(move || {
            Box::pin(async move {
                starts.fetch_add(1, Ordering::SeqCst);
                Ok(feed as Arc<dyn ObservationFeed>)
            })
        })
    }
}

#[async_trait]
impl ObservationFeed for ControlledFeed {
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        let stopped = self.stopped.clone();
        let _stopped = OnDrop::new(move || stopped.fire());
        let Some(mut commands) = self.commands.lock().unwrap().take() else { return Ok(()) };
        while let Some(command) = commands.recv().await {
            match command {
                Command::Emit(body, delivered) => {
                    emit.emit(body).await;
                    let _ = delivered.send(());
                }
                Command::Fail(error) => return Err(ObservationFailure::Trail(error)),
            }
        }
        Ok(())
    }
}

fn body(value: i32) -> Vec<u8> {
    format!(r#"{{"value":{value}}}"#).into_bytes()
}

fn value(opening: &ObservationOpening) -> (String, u64, Vec<u8>) {
    match opening {
        ObservationOpening::Value { epoch, revision, body } => (epoch.clone(), *revision, body.clone()),
        other => panic!("expected a value opening, got {other:?}"),
    }
}

fn hub(linger: Duration, ring: usize, subscriber_capacity: usize) -> ObservationHub {
    hub_on(ContinuousRuntimeClock::shared(), linger, ring, subscriber_capacity)
}

fn hub_on(clock: SharedClock, linger: Duration, ring: usize, subscriber_capacity: usize) -> ObservationHub {
    ObservationHub::with_limits("boot", clock, linger, ring, subscriber_capacity)
}

fn default_hub() -> ObservationHub {
    hub(Duration::from_secs(60), 256, 256)
}

fn subscribe(
    hub: &ObservationHub,
    topic: &str,
    topic_class: ObservationTopicClass,
    resume: Option<ObservationResume>,
    make_feed: ObservationFeedMaker,
) -> tokio::task::JoinHandle<Result<ObservationSubscription, TrailError>> {
    let hub = hub.clone();
    let key = ObservationKey::topic(topic);
    tokio::spawn(async move { hub.subscribe(key, topic_class, resume, make_feed).await })
}

const STATE: ObservationTopicClass = ObservationTopicClass::State;
const FLOW: ObservationTopicClass = ObservationTopicClass::Flow;

#[tokio::test]
async fn two_subscribers_share_one_source_and_make_feed_runs_once() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let first = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    let second = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    feed.send(body(1)).await;
    let subscriptions = [first.await.unwrap().unwrap(), second.await.unwrap().unwrap()];
    assert_eq!(starts.load(Ordering::SeqCst), 1);
    let (epoch, revision, opened) = value(&subscriptions[0].opening);
    assert_eq!(epoch, "boot.1");
    assert_eq!(opened, body(1));
    for subscription in &subscriptions {
        assert_eq!(
            subscription.opening,
            ObservationOpening::Value { epoch: "boot.1".to_owned(), revision, body: body(1) }
        );
    }
    assert_eq!(hub.inventory().iter().map(|entry| entry.subscribers).collect::<Vec<_>>(), vec![2]);
    hub.shutdown().await;
}

#[tokio::test]
async fn equal_bytes_do_not_bump_the_revision_nor_wake_anyone() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let opened = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    feed.send(body(1)).await;
    let mut subscription = opened.await.unwrap().unwrap();
    let (_, opened_revision, _) = value(&subscription.opening);
    feed.send(body(1)).await;
    feed.send(body(2)).await;
    match subscription.messages.next().await {
        Some(ObservationMessage::State { revision, body: received, .. }) => {
            assert_eq!(revision, opened_revision + 1);
            assert_eq!(received, body(2));
        }
        other => panic!("expected a state message, got {other:?}"),
    }
    hub.shutdown().await;
}

#[tokio::test]
async fn resume_at_the_current_epoch_and_revision_opens_unchanged_and_another_epoch_opens_with_the_value() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let opened = subscribe(&hub, "sessions", STATE, None, feed.maker(&starts));
    feed.send(body(7)).await;
    let (_, revision, _) = value(&opened.await.unwrap().unwrap().opening);
    let current = ObservationResume { epoch: "boot.1".to_owned(), position: revision };
    let unchanged = subscribe(&hub, "sessions", STATE, Some(current), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(unchanged.opening, ObservationOpening::Unchanged { epoch: "boot.1".to_owned(), revision });
    let older = ObservationResume { epoch: "older-boot.1".to_owned(), position: revision };
    let other_epoch = subscribe(&hub, "sessions", STATE, Some(older), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(other_epoch.opening, ObservationOpening::Value { epoch: "boot.1".to_owned(), revision, body: body(7) });
    hub.shutdown().await;
}

#[tokio::test]
async fn the_last_subscriber_leaving_stops_the_source_after_the_linger() {
    let clock = Arc::new(FakeRuntimeClock::new(1_000));
    let hub = hub_on(clock.clone(), Duration::from_millis(10), 256, 256);
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let opened = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    feed.send(body(1)).await;
    let subscription = opened.await.unwrap().unwrap();
    let (_, first_revision, _) = value(&subscription.opening);
    subscription.close();
    subscription.close();
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(10_000_000);
    feed.stopped.wait().await;
    assert!(hub.inventory().is_empty());

    let restarted = ControlledFeed::new();
    let reopened = subscribe(&hub, "devices", STATE, None, restarted.maker(&starts));
    restarted.send(body(1)).await;
    let (epoch, revision, reopened_body) = value(&reopened.await.unwrap().unwrap().opening);
    assert_eq!(epoch, "boot.2");
    assert_eq!(reopened_body, body(1));
    assert!(revision > first_revision);
    assert_eq!(starts.load(Ordering::SeqCst), 2);
    hub.shutdown().await;
}

#[tokio::test]
async fn a_subscriber_arriving_inside_the_linger_reuses_the_running_source() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let opened = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    feed.send(body(1)).await;
    let first = opened.await.unwrap().unwrap();
    let (_, first_revision, _) = value(&first.opening);
    first.close();
    assert_eq!(hub.inventory().iter().map(|entry| entry.subscribers).collect::<Vec<_>>(), vec![0]);
    let again = subscribe(&hub, "devices", STATE, None, feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(
        again.opening,
        ObservationOpening::Value { epoch: "boot.1".to_owned(), revision: first_revision, body: body(1) }
    );
    assert_eq!(starts.load(Ordering::SeqCst), 1);
    assert_eq!(hub.inventory().iter().map(|entry| entry.subscribers).collect::<Vec<_>>(), vec![1]);
    hub.shutdown().await;
}

#[tokio::test]
async fn revisions_are_hub_wide_strictly_increasing_across_keys_and_above_an_earlier_daemon_run() {
    let earlier =
        ObservationHub::with_limits("earlier", ContinuousRuntimeClock::shared(), Duration::from_secs(60), 256, 256);
    let earlier_feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let earlier_opened = subscribe(&earlier, "devices", STATE, None, earlier_feed.maker(&starts));
    earlier_feed.send(body(1)).await;
    let mut earlier_subscription = earlier_opened.await.unwrap().unwrap();
    earlier_feed.send(body(2)).await;
    let Some(ObservationMessage::State { revision: earlier_last, .. }) = earlier_subscription.messages.next().await
    else {
        panic!("expected a state message");
    };
    earlier.shutdown().await;
    // The revision seed is the wall clock in microseconds: let it move past the earlier run's last.
    let moved = SystemTime::now().duration_since(UNIX_EPOCH).unwrap() + Duration::from_micros(100);
    while SystemTime::now().duration_since(UNIX_EPOCH).unwrap() < moved {
        std::hint::spin_loop();
    }

    let hub = default_hub();
    let devices = ControlledFeed::new();
    let sessions = ControlledFeed::new();
    let devices_opened = subscribe(&hub, "devices", STATE, None, devices.maker(&starts));
    devices.send(body(1)).await;
    let (_, devices_revision, _) = value(&devices_opened.await.unwrap().unwrap().opening);
    let sessions_opened = subscribe(&hub, "sessions", STATE, None, sessions.maker(&starts));
    sessions.send(body(1)).await;
    let (_, sessions_revision, _) = value(&sessions_opened.await.unwrap().unwrap().opening);
    assert!(devices_revision > earlier_last);
    assert!(sessions_revision > devices_revision);
    hub.shutdown().await;
}

fn event(offset: u64, value: i32) -> ObservationFlowEvent {
    ObservationFlowEvent { offset, body: body(value) }
}

fn position(offset: u64, replay: Vec<ObservationFlowEvent>, resync: bool) -> ObservationOpening {
    ObservationOpening::Position { epoch: "boot.1".to_owned(), offset, replay, resync }
}

#[tokio::test]
async fn flow_offsets_start_at_one_and_a_fresh_subscriber_starts_at_the_tip() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let mut subscription = subscribe(&hub, "crashes", FLOW, None, feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(subscription.opening, position(0, Vec::new(), false));
    feed.send(body(1)).await;
    feed.send(body(2)).await;
    assert_eq!(subscription.messages.next().await, Some(ObservationMessage::Event(event(1, 1))));
    assert_eq!(subscription.messages.next().await, Some(ObservationMessage::Event(event(2, 2))));
    let late = subscribe(&hub, "crashes", FLOW, None, feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(late.opening, position(2, Vec::new(), false));
    hub.shutdown().await;
}

#[tokio::test]
async fn resume_inside_the_ring_replays_the_missed_events_and_outside_it_or_in_another_epoch_resyncs() {
    let hub = hub(Duration::from_secs(60), 4, 256);
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let first = subscribe(&hub, "crashes", FLOW, None, feed.maker(&starts)).await.unwrap().unwrap();
    for index in 1..=6 {
        feed.send(body(index)).await;
    }
    first.close();
    let resume = |epoch: &str, position: u64| Some(ObservationResume { epoch: epoch.to_owned(), position });
    let covered = subscribe(&hub, "crashes", FLOW, resume("boot.1", 3), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(
        covered.opening,
        position(3, (4..=6).map(|index| event(index, i32::try_from(index).unwrap())).collect(), false)
    );
    let oldest = subscribe(&hub, "crashes", FLOW, resume("boot.1", 2), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(
        oldest.opening,
        position(2, (3..=6).map(|index| event(index, i32::try_from(index).unwrap())).collect(), false)
    );
    let gap = subscribe(&hub, "crashes", FLOW, resume("boot.1", 1), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(gap.opening, position(6, Vec::new(), true));
    let other =
        subscribe(&hub, "crashes", FLOW, resume("older-boot.1", 5), feed.maker(&starts)).await.unwrap().unwrap();
    assert_eq!(other.opening, position(6, Vec::new(), true));
    hub.shutdown().await;
}

#[tokio::test]
async fn a_slow_flow_subscriber_gets_the_drop_count_before_its_next_event() {
    let hub = hub(Duration::from_secs(60), 256, 2);
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let mut slow = subscribe(&hub, "crashes", FLOW, None, feed.maker(&starts)).await.unwrap().unwrap();
    for index in 1..=5 {
        feed.send(body(index)).await;
    }
    assert_eq!(slow.messages.next().await, Some(ObservationMessage::Event(event(1, 1))));
    assert_eq!(slow.messages.next().await, Some(ObservationMessage::Event(event(2, 2))));
    feed.send(body(6)).await;
    assert_eq!(slow.messages.next().await, Some(ObservationMessage::Dropped { count: 3 }));
    assert_eq!(slow.messages.next().await, Some(ObservationMessage::Event(event(6, 6))));
    hub.shutdown().await;
}

#[tokio::test]
async fn a_feed_that_fails_ends_every_subscriber_with_the_error_and_leaves_the_hub() {
    let hub = default_hub();
    let feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let first = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    let second = subscribe(&hub, "devices", STATE, None, feed.maker(&starts));
    feed.send(body(1)).await;
    let subscriptions = [first.await.unwrap().unwrap(), second.await.unwrap().unwrap()];
    let failure = TrailError::new(TrailErrorCode::CapabilityUnavailable, "gone");
    feed.fail(failure.clone());
    for mut subscription in subscriptions {
        assert_eq!(
            subscription.messages.next().await,
            Some(ObservationMessage::Ended { reason: ObservationEndReason::Error, error: Some(failure.clone()) })
        );
        assert_eq!(subscription.messages.next().await, None);
    }
    assert!(hub.inventory().is_empty());
    hub.shutdown().await;
}

#[tokio::test]
async fn shutdown_ends_every_subscriber_with_a_retryable_daemon_unavailable_error() {
    let hub = default_hub();
    let state_feed = ControlledFeed::new();
    let flow_feed = ControlledFeed::new();
    let starts = Arc::new(AtomicUsize::new(0));
    let opened = subscribe(&hub, "devices", STATE, None, state_feed.maker(&starts));
    state_feed.send(body(1)).await;
    let state = opened.await.unwrap().unwrap();
    let flow = subscribe(&hub, "crashes", FLOW, None, flow_feed.maker(&starts)).await.unwrap().unwrap();
    hub.shutdown().await;
    for mut subscription in [state, flow] {
        match subscription.messages.next().await {
            Some(ObservationMessage::Ended { reason, error }) => {
                assert_eq!(reason, ObservationEndReason::Error);
                let error = error.unwrap();
                assert_eq!(error.code, TrailErrorCode::DaemonUnavailable);
                assert!(error.retryable);
            }
            other => panic!("expected the subscription to end, got {other:?}"),
        }
        assert_eq!(subscription.messages.next().await, None);
    }
    assert!(hub.inventory().is_empty());
}

#[tokio::test]
async fn a_state_feed_that_fails_before_its_first_value_fails_the_subscribe() {
    let hub = default_hub();
    let failure = TrailError::new(TrailErrorCode::DeviceNotReady, "not booted");
    let thrown = failure.clone();
    let make_feed: ObservationFeedMaker =
        Box::new(move || Box::pin(async move { Err(ObservationFailure::Trail(thrown)) }));
    let outcome = subscribe(&hub, "devices", STATE, None, make_feed).await.unwrap();
    assert_eq!(outcome.err(), Some(failure));
    assert!(hub.inventory().is_empty());
    hub.shutdown().await;
}
