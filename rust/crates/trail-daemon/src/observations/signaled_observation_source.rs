//! A state read again when the platform signals a change, instead of on a timer.

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use tokio::sync::watch;
use trail_api as api;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, EventSender, EventStream, OwnedTask, SharedClock, ThrowingEventSender,
    ThrowingEventStream, TrailError, TrailErrorCode, event_stream, monotonic_deadline, throwing_event_stream,
};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::ObservationTopicClass;

use super::{
    ObservationFeed, ObservationKey, ObservationPollExceptionEntry, ObservationTopicDescriptor,
    ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed,
};
use crate::wire::{ObservationFailure, observation_public_error};

static LOG: Logger = Logger::new(Area::Daemon, "observations");

/// A value a state topic can carry: equal values are not sent again.
pub trait ObservedValue: Serialize + Clone + PartialEq + Send + Sync + 'static {}

impl<Value: Serialize + Clone + PartialEq + Send + Sync + 'static> ObservedValue for Value {}

/// What a per-device state topic carries: the reading, or why there is none right now.
///
/// A device that is off, a Session that is not there yet or a capability the device lacks is a
/// value, not the end of the subscription: the subscriber stays and gets the reading when it is
/// back.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "lowercase")]
pub enum ObservationReading<Value> {
    Available { data: Value },
    Unavailable { error: api::TrailError },
}

impl<Value> ObservationReading<Value> {
    /// Why there is no reading, as the topic's subscribers are told.
    pub(super) fn unavailable(failure: ObservationFailure) -> Self {
        let error = observation_public_error(failure);
        Self::Unavailable { error: trail_wire::error_model(&error, ObservationTopicRegistry::PAYLOAD_CORRELATION_ID) }
    }
}

/// How a signal source that ended, or could not open, is opened again: after `initial`, doubling up
/// to `maximum` while it keeps failing, back to `initial` once a signal arrives. A device that
/// restarts, or a Session that retires, ends the signal; the topic must not fall back to the safety
/// interval for the rest of its subscription.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SignaledObservationRetry {
    pub initial: Duration,
    pub maximum: Duration,
}

impl Default for SignaledObservationRetry {
    fn default() -> Self {
        Self { initial: Duration::from_secs(1), maximum: Duration::from_secs(30) }
    }
}

impl SignaledObservationRetry {
    fn next(self, delay: Duration) -> Duration {
        (delay * 2).min(self.maximum)
    }
}

pub type OpenSignals = Arc<dyn Fn() -> BoxFuture<'static, Result<EventStream<()>, ObservationFailure>> + Send + Sync>;
pub type OpenRecoveries = Arc<dyn Fn() -> EventStream<()> + Send + Sync>;
pub type ReadObservation<Value> = Arc<dyn Fn() -> BoxFuture<'static, Result<Value, ObservationFailure>> + Send + Sync>;

/// The read-on-signal loop of one observation.
///
/// Coalescing: a signal raises one pending flag; only the signal that raises it queues a wake-up.
/// The flag is lowered right before each read, so any number of signals during the debounce, or
/// during a read, is one read after it. The safety timer restarts after every read, so a signal
/// read pushes the next net read back instead of adding one.
///
/// The signal source opens before the first read, so a change right after that read is not lost. A
/// source that ends or cannot open is opened again ([`SignaledObservationRetry`]); once it is open
/// again, one read catches what changed while it was gone.
#[derive(Clone)]
pub struct SignaledObservationSource<Value> {
    pub name: String,
    /// Reads at least this often without a signal; `None` when only signals can change the state.
    pub safety_interval: Option<Duration>,
    /// The cadence while no signal source is open, when it is shorter than the safety interval.
    pub unsignaled_interval: Option<Duration>,
    pub debounce: Duration,
    /// The least time from one read's start to the next signal-driven read's: a source that signals
    /// every frame (an animation) is read at this pace, never faster.
    pub minimum_read_spacing: Duration,
    pub signal_retry: SignaledObservationRetry,
    /// The last-resort poll this observation's timer is, when it is one.
    pub poll_exception: Option<ObservationPollExceptionEntry>,
    pub clock: SharedClock,
    pub signals: OpenSignals,
    /// Signals that the device may have become reachable: it is read again only while the last
    /// reading needs it.
    pub recoveries: OpenRecoveries,
    pub needs_recovery: fn(&Value) -> bool,
    pub read: ReadObservation<Value>,
}

impl<Value> SignaledObservationSource<Value> {
    /// A source read after each signal of `signals` and never on a timer.
    pub fn new(
        name: impl Into<String>,
        debounce: Duration,
        signals: OpenSignals,
        read: ReadObservation<Value>,
    ) -> Self {
        Self {
            name: name.into(),
            safety_interval: None,
            unsignaled_interval: None,
            debounce,
            minimum_read_spacing: Duration::ZERO,
            signal_retry: SignaledObservationRetry::default(),
            poll_exception: None,
            clock: ContinuousRuntimeClock::shared(),
            signals,
            recoveries: Arc::new(ended),
            needs_recovery: |_| false,
            read,
        }
    }
}

/// A stream that is already over.
fn ended() -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    sender.finish();
    stream
}

enum Wake {
    Signal,
    Safety { round: u64 },
}

impl<Value: ObservedValue> SignaledObservationSource<Value> {
    /// First the current value; later elements only when the value changed. The loop, its timer and
    /// the signal source stop when the stream is dropped.
    pub fn values(self) -> ThrowingEventStream<Value, ObservationFailure> {
        let (sender, stream) = throwing_event_stream(Buffering::Newest(1));
        let output = sender.clone();
        let source = Arc::new(self);
        let task = OwnedTask::spawn(async move {
            match source.run(&output).await {
                ObservationFailure::Cancelled => output.finish(),
                error => {
                    LOG.debug(
                        "Signaled observation ended with an error",
                        &[
                            ("topic", LogValue::private(&source.name)),
                            ("error.type", LogValue::public(error.type_name())),
                        ],
                    );
                    output.fail(error);
                }
            }
        });
        sender.on_termination(move |_| drop(task));
        stream
    }

    /// Reads for as long as the observation lives; returns what ended it.
    async fn run(self: &Arc<Self>, output: &ThrowingEventSender<Value, ObservationFailure>) -> ObservationFailure {
        let (wake, mut wakes) = event_stream(Buffering::Unbounded);
        let pending = Arc::new(Latch::default());
        LOG.debug(
            "Signaled observation started",
            &[
                ("topic", LogValue::private(&self.name)),
                ("safetyInterval", describe(self.safety_interval)),
                ("debounce", LogValue::public(self.debounce)),
            ],
        );
        if let Some(exception) = &self.poll_exception {
            LOG.debug(
                "Observation reads on a timer: a last-resort poll, the platform has no event for it",
                &[
                    ("topic", LogValue::private(&self.name)),
                    ("pollException", LogValue::public(exception.code)),
                    ("interval", LogValue::public(exception.interval)),
                ],
            );
        }
        // Subscribed before the first read: a change between that read and the subscription would
        // otherwise wait for the safety interval.
        let recovery = Arc::new(SignaledObservationRecovery::default());
        let opened_mark = recovery.retry_mark();
        let opened = self.open_signals().await;
        recovery.set_signal_open(opened.is_some());
        let _forwarder = self.start_forwarding(opened, opened_mark, wake.clone(), pending.clone(), recovery.clone());
        let _recovery_relay = self.start_recovery_relay(wake.clone(), pending.clone(), recovery.clone());

        let mut last_read_at = self.clock.now();
        pending.lower();
        let mut last = match (self.read)().await {
            Ok(value) => value,
            Err(error) => return error,
        };
        recovery.record((self.needs_recovery)(&last));
        output.send(last.clone());
        let mut round = 0;
        let mut timer = self.start_timer(round, &wake, recovery.is_signal_open());

        while let Some(reason) = wakes.next().await {
            match reason {
                Wake::Signal => {
                    self.clock.sleep_for(self.debounce).await;
                    self.clock.sleep_until(monotonic_deadline(self.minimum_read_spacing, last_read_at)).await;
                }
                // A timer of a round that already read (a signal came first): nothing to do.
                Wake::Safety { round: woken } if woken != round => continue,
                Wake::Safety { .. } => {}
            }
            drop(timer);
            pending.lower();
            last_read_at = self.clock.now();
            let value = match (self.read)().await {
                Ok(value) => value,
                Err(error) => return error,
            };
            recovery.record((self.needs_recovery)(&value));
            if value != last {
                last = value.clone();
                output.send(value);
            }
            round += 1;
            timer = self.start_timer(round, &wake, recovery.is_signal_open());
        }
        ObservationFailure::Cancelled
    }

    /// Opens the platform's signal source; `None` (logged at debug) when it cannot, which leaves
    /// the safety timer until the next attempt.
    async fn open_signals(&self) -> Option<EventStream<()>> {
        match (self.signals)().await {
            Ok(stream) => Some(stream),
            Err(ObservationFailure::Cancelled) => None,
            Err(error) => {
                LOG.debug(
                    "Observation change signal unavailable; re-reading on the safety interval until it opens again",
                    &[
                        ("topic", LogValue::private(&self.name)),
                        ("safetyInterval", describe(self.safety_interval)),
                        ("error.type", LogValue::public(error.type_name())),
                    ],
                );
                None
            }
        }
    }

    /// Relays the platform's signals as wake-ups, starting with `opened` (`None`: it could not
    /// open; `mark` is the recovery mark taken before that attempt). A source that ends, or cannot
    /// open, is opened again after the retry delay, or as soon as the device has come back since the
    /// source was found closed; a reopened source queues one wake-up for what changed while none was
    /// open.
    fn start_forwarding(
        self: &Arc<Self>,
        opened: Option<EventStream<()>>,
        mut mark: u64,
        wake: EventSender<Wake>,
        pending: Arc<Latch>,
        recovery: Arc<SignaledObservationRecovery>,
    ) -> OwnedTask<()> {
        let source = self.clone();
        OwnedTask::spawn(async move {
            let queue = || {
                if pending.raise() {
                    wake.send(Wake::Signal);
                }
            };
            let mut changes = opened;
            let mut delay = source.signal_retry.initial;
            loop {
                if let Some(mut current) = changes.take() {
                    while current.next().await.is_some() {
                        delay = source.signal_retry.initial;
                        queue();
                    }
                    mark = recovery.retry_mark();
                    recovery.set_signal_open(false);
                    // Re-arms the timer at the unsignaled cadence now, not after the safety
                    // interval.
                    if source.unsignaled_interval.is_some() {
                        queue();
                    }
                    LOG.debug(
                        "Observation change signal ended; opening it again",
                        &[
                            ("topic", LogValue::private(&source.name)),
                            ("retryIn", LogValue::public(delay)),
                            ("safetyInterval", describe(source.safety_interval)),
                        ],
                    );
                }
                // A device that came back (`recovery`) opens the source now, not after the backoff.
                recovery.wait_for_retry(mark, source.clock.sleep_for(delay)).await;
                delay = source.signal_retry.next(delay);
                mark = recovery.retry_mark();
                changes = source.open_signals().await;
                recovery.set_signal_open(changes.is_some());
                if changes.is_some() {
                    LOG.debug("Observation change signal open again", &[("topic", LogValue::private(&source.name))]);
                    queue();
                }
            }
        })
    }

    /// Relays `recoveries` as wake-ups while the last reading needs one.
    fn start_recovery_relay(
        &self,
        wake: EventSender<Wake>,
        pending: Arc<Latch>,
        recovery: Arc<SignaledObservationRecovery>,
    ) -> OwnedTask<()> {
        let mut recoveries = (self.recoveries)();
        OwnedTask::spawn(async move {
            while recoveries.next().await.is_some() {
                if recovery.is_recovering() && pending.raise() {
                    wake.send(Wake::Signal);
                }
            }
        })
    }

    /// The timer of the next read without a signal; `None` when only signals and recoveries wake
    /// the loop.
    fn start_timer(&self, round: u64, wake: &EventSender<Wake>, signal_open: bool) -> Option<OwnedTask<()>> {
        let unsignaled = self.unsignaled_interval.filter(|_| !signal_open);
        let interval = [self.safety_interval, unsignaled].into_iter().flatten().min()?;
        let deadline = monotonic_deadline(interval, self.clock.now());
        let (clock, wake) = (self.clock.clone(), wake.clone());
        Some(OwnedTask::spawn(async move {
            clock.sleep_until(deadline).await;
            wake.send(Wake::Safety { round });
        }))
    }
}

fn describe(interval: Option<Duration>) -> LogValue {
    interval.map_or_else(|| LogValue::public("none"), LogValue::public)
}

/// "A signal arrived since the last read began", shared by the signal relay and the loop.
#[derive(Default)]
struct Latch(AtomicBool);

impl Latch {
    /// Raises the flag; true when it was down (this signal is the one that queues a wake-up).
    fn raise(&self) -> bool {
        !self.0.swap(true, Ordering::AcqRel)
    }

    fn lower(&self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Whether the last reading of a signaled observation is waiting for its device to come back, and
/// the kick that reopens the signal source when it does.
struct SignaledObservationRecovery {
    recovering: AtomicBool,
    /// Whether the platform's signal source is open now (the timer's cadence depends on it).
    signal_open: AtomicBool,
    /// How many times the device came back.
    returned: watch::Sender<u64>,
}

impl Default for SignaledObservationRecovery {
    fn default() -> Self {
        Self {
            recovering: AtomicBool::new(false),
            signal_open: AtomicBool::new(false),
            returned: watch::Sender::new(0),
        }
    }
}

impl SignaledObservationRecovery {
    fn is_signal_open(&self) -> bool {
        self.signal_open.load(Ordering::Acquire)
    }

    fn set_signal_open(&self, open: bool) {
        self.signal_open.store(open, Ordering::Release);
    }

    fn is_recovering(&self) -> bool {
        self.recovering.load(Ordering::Acquire)
    }

    /// Keeps whether the newest reading needs recovery; a reading that no longer does (the device is
    /// back) kicks a signal source waiting to be opened again.
    fn record(&self, needs_recovery: bool) {
        let was_recovering = self.recovering.swap(needs_recovery, Ordering::AcqRel);
        if was_recovering && !needs_recovery {
            self.returned.send_modify(|count| *count += 1);
        }
    }

    /// Marks the moment a signal source was found closed (or is about to be opened): a device that
    /// comes back after it ends the retry wait at once, even when the wait starts later.
    fn retry_mark(&self) -> u64 {
        *self.returned.borrow()
    }

    /// Waits out the retry delay, or less when the device has come back since `mark`.
    async fn wait_for_retry(&self, mark: u64, delay: impl Future<Output = ()>) {
        let mut returned = self.returned.subscribe();
        tokio::select! {
            () = delay => {}
            // The sender lives in `self`, so the wait ends only when the count moves.
            _ = returned.wait_for(|count| *count != mark) => {}
        }
    }
}

pub type OpenDeviceSignals = Arc<
    dyn Fn(DeviceId, ObservationKey) -> BoxFuture<'static, Result<EventStream<()>, ObservationFailure>> + Send + Sync,
>;
pub type ReadDevice<Value> =
    Arc<dyn Fn(DeviceId, ObservationKey) -> BoxFuture<'static, Result<Value, ObservationFailure>> + Send + Sync>;

/// A per-device state topic read again when the platform signals a change: a single loop per
/// (topic, device, parameters), alive only while somebody subscribes. It reads once at start, then
/// after each signal (`debounce` later, so a burst is one read) and every `safety_interval` without
/// one, as a net for a change the platform does not signal.
///
/// `read` is the finite read the REST route does, a failure is an `unavailable` reading and the loop
/// goes on, and only a changed reading is sent. A signal source that cannot open, ends or fails is
/// opened again with a backoff (`signal_retry`), the safety interval covering the gap.
///
/// `recoveries` says the device may have become reachable (another Trail let go of it, the host
/// reported a boot or an adb transport). It reads again only while the last reading is
/// `unavailable`, so a device held elsewhere or still booting comes back on the event instead of on
/// the retry backoff or the safety interval.
///
/// `unsignaled_interval` (when shorter than the safety interval) is the cadence while no signal
/// source is open: a state that must stay current even when the platform cannot signal it (an
/// Android device whose lock keeps the Runner, the signal's source, down).
///
/// `poll_exception` names the last-resort poll this topic's timer is, so a timer read is never
/// silent. No `safety_interval` means no safety read: the state cannot change while the device runs,
/// so only the first read, signals and recoveries read it.
#[derive(Clone)]
pub struct SignaledDeviceTopic<Value> {
    pub name: &'static str,
    pub safety_interval: Option<Duration>,
    pub unsignaled_interval: Option<Duration>,
    pub debounce: Duration,
    pub minimum_read_spacing: Duration,
    pub signal_retry: SignaledObservationRetry,
    pub poll_exception: Option<ObservationPollExceptionEntry>,
    pub signals: OpenDeviceSignals,
    pub recoveries: OpenRecoveries,
    pub read: ReadDevice<Value>,
}

impl<Value: ObservedValue> SignaledDeviceTopic<Value> {
    pub fn new(
        name: &'static str,
        safety_interval: Option<Duration>,
        signals: OpenDeviceSignals,
        recoveries: OpenRecoveries,
        read: ReadDevice<Value>,
    ) -> Self {
        Self {
            name,
            safety_interval,
            unsignaled_interval: None,
            debounce: Duration::from_millis(150),
            minimum_read_spacing: Duration::ZERO,
            signal_retry: SignaledObservationRetry::default(),
            poll_exception: None,
            signals,
            recoveries,
            read,
        }
    }

    /// The feed of one key; a key without a device is refused.
    pub fn feed(self, key: &ObservationKey) -> Result<Arc<dyn ObservationFeed>, ObservationFailure> {
        let (device_id, key) = (device_of(self.name, key)?, key.clone());
        Ok(Arc::new(StateObservationFeed::new(move || {
            let source = self.source(&device_id, &key);
            Box::pin(async move { Ok(source.values()) })
        })))
    }

    pub fn descriptor(self) -> ObservationTopicDescriptor {
        let name = self.name;
        ObservationTopicDescriptor {
            name: name.to_owned(),
            topic_class: ObservationTopicClass::State,
            scope: ObservationTopicScope::Device,
            make_feed: Arc::new(move |key, _| {
                let feed = self.clone().feed(&key);
                Box::pin(async move { feed })
            }),
        }
    }

    fn source(
        &self,
        device_id: &DeviceId,
        key: &ObservationKey,
    ) -> SignaledObservationSource<ObservationReading<Value>> {
        let (signals, read) = (self.signals.clone(), self.read.clone());
        let (signal_device, signal_key) = (device_id.clone(), key.clone());
        let (read_device, read_key) = (device_id.clone(), key.clone());
        SignaledObservationSource {
            safety_interval: self.safety_interval,
            unsignaled_interval: self.unsignaled_interval,
            minimum_read_spacing: self.minimum_read_spacing,
            signal_retry: self.signal_retry,
            poll_exception: self
                .poll_exception
                .clone()
                .filter(|exception| exception.platforms.contains(&device_id.namespace().platform())),
            recoveries: self.recoveries.clone(),
            needs_recovery: |reading| matches!(reading, ObservationReading::Unavailable { .. }),
            ..SignaledObservationSource::new(
                self.name,
                self.debounce,
                Arc::new(move || signals(signal_device.clone(), signal_key.clone())),
                Arc::new(move || {
                    let (read, device_id, key) = (read.clone(), read_device.clone(), read_key.clone());
                    Box::pin(async move {
                        let read = || read(device_id.clone(), key.clone());
                        match read_past_mutations(20, Duration::from_millis(100), read).await {
                            Ok(data) => Ok(ObservationReading::Available { data }),
                            Err(ObservationFailure::Cancelled) => Err(ObservationFailure::Cancelled),
                            Err(error) => Ok(ObservationReading::unavailable(error)),
                        }
                    })
                }),
            )
        }
    }
}

/// The device a per-device topic was asked for.
pub(super) fn device_of(topic: &str, key: &ObservationKey) -> Result<DeviceId, TrailError> {
    key.device_id.clone().ok_or_else(|| {
        TrailError::new(TrailErrorCode::InvalidArgument, format!("The {topic} topic needs a device."))
            .detail("field", "deviceId")
    })
}

/// A read that met one of the device's own mutations in flight (`observation_stale`: an input the
/// screen is still answering) is not a reading to publish: the same read again a moment later is.
/// Only after `attempts` stale reads does the staleness go out, as an unavailable reading.
async fn read_past_mutations<Value, Reading>(
    attempts: usize,
    pause: Duration,
    read: impl Fn() -> Reading,
) -> Result<Value, ObservationFailure>
where
    Reading: Future<Output = Result<Value, ObservationFailure>>,
{
    let mut attempt = 1;
    loop {
        match read().await {
            Err(ObservationFailure::Trail(error))
                if error.code == TrailErrorCode::ObservationStale && attempt < attempts =>
            {
                attempt += 1;
                tokio::time::sleep(pause).await;
            }
            finished => return finished,
        }
    }
}

#[cfg(test)]
#[path = "signaled_observation_source_tests.rs"]
mod tests;
