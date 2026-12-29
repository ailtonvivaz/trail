//! The read-on-signal loop, on a clock the tests move.

use std::sync::Mutex;
use std::sync::atomic::AtomicUsize;

use trail_base::DeviceNamespace;
use trail_base::testing::FakeRuntimeClock;

use super::*;
use crate::locking::locked;
use crate::observations::{ObservationClientIdentity, ObservationEmitter};

/// Long enough to never fire inside a test.
const NEVER: Duration = Duration::from_secs(3_600);

fn milliseconds(count: u64) -> u64 {
    count * 1_000_000
}

/// The device a read looks at, and how many reads it took.
struct Device {
    value: Mutex<i64>,
    reads: watch::Sender<usize>,
}

impl Device {
    fn new(value: i64) -> Arc<Self> {
        Arc::new(Self { value: Mutex::new(value), reads: watch::Sender::new(0) })
    }

    fn set(&self, value: i64) {
        *locked(&self.value) = value;
    }

    fn reads(&self) -> usize {
        *self.reads.borrow()
    }

    async fn wait_for_reads(&self, count: usize) {
        self.reads.subscribe().wait_for(|reads| *reads >= count).await.unwrap();
    }

    fn reader(self: &Arc<Self>) -> ReadObservation<i64> {
        let device = self.clone();
        Arc::new(move || {
            let value = *locked(&device.value);
            device.reads.send_modify(|reads| *reads += 1);
            Box::pin(async move { Ok(value) })
        })
    }
}

/// Opens a signal source in a scripted way, counting the attempts.
struct Opens {
    count: watch::Sender<usize>,
}

impl Opens {
    fn new() -> Arc<Self> {
        Arc::new(Self { count: watch::Sender::new(0) })
    }

    fn count(&self) -> usize {
        *self.count.borrow()
    }

    async fn wait_for(&self, count: usize) {
        self.count.subscribe().wait_for(|opens| *opens >= count).await.unwrap();
    }

    /// `script` answers the n-th attempt, counting from 1.
    fn scripted(
        self: &Arc<Self>,
        script: impl Fn(usize) -> Result<EventStream<()>, ObservationFailure> + Send + Sync + 'static,
    ) -> OpenSignals {
        let opens = self.clone();
        Arc::new(move || {
            opens.count.send_modify(|count| *count += 1);
            let answer = script(opens.count());
            Box::pin(async move { answer })
        })
    }
}

fn signal() -> (EventSender<()>, EventStream<()>) {
    event_stream(Buffering::Unbounded)
}

/// A source that hands `stream` over once and stays silent when opened again.
fn once(stream: EventStream<()>) -> OpenSignals {
    let stream = Mutex::new(Some(stream));
    Arc::new(move || {
        let stream = locked(&stream).take();
        Box::pin(async move { stream.ok_or(ObservationFailure::Cancelled) })
    })
}

/// A stream nobody signals.
fn silent() -> EventStream<()> {
    let (sender, stream) = signal();
    std::mem::forget(sender);
    stream
}

fn unavailable(message: &str) -> ObservationFailure {
    TrailError::new(TrailErrorCode::DeviceNotReady, message).into()
}

fn source(clock: &Arc<FakeRuntimeClock>, signals: OpenSignals, device: &Arc<Device>) -> SignaledObservationSource<i64> {
    SignaledObservationSource {
        safety_interval: Some(NEVER),
        clock: clock.clone(),
        ..SignaledObservationSource::new("test", Duration::ZERO, signals, device.reader())
    }
}

/// Lets every task that can run do so. The clock stands still, so what is left waits for the test.
async fn settle() {
    for _ in 0..64 {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn it_reads_once_at_start_again_on_a_signal_and_sends_only_changed_values() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let mut values = source(&clock, once(signals), &device).values();
    assert_eq!(values.next().await, Ok(Some(0)));

    device.set(1);
    sender.send(());
    assert_eq!(values.next().await, Ok(Some(1)));
    assert_eq!(device.reads(), 2);

    // A signal with nothing changed reads but sends nothing: the next value is the change.
    sender.send(());
    device.wait_for_reads(3).await;
    device.set(2);
    sender.send(());
    assert_eq!(values.next().await, Ok(Some(2)));
    assert_eq!(device.reads(), 4);
}

#[tokio::test]
async fn signals_during_the_debounce_are_one_read() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let mut observed = source(&clock, once(signals), &device);
    observed.debounce = Duration::from_millis(200);
    let mut values = observed.values();
    values.next().await.unwrap();

    sender.send(());
    clock.wait_for_sleep_until(milliseconds(200)).await;
    for _ in 0..4 {
        sender.send(());
    }
    settle().await;
    clock.advance_to(milliseconds(200));
    device.wait_for_reads(2).await;

    // One more signal is the next read: the five before it made exactly one.
    settle().await;
    sender.send(());
    clock.advance_to_sleep_until(milliseconds(400)).await;
    device.wait_for_reads(3).await;
    settle().await;
    assert_eq!(device.reads(), 3);
}

#[tokio::test]
async fn signals_during_a_read_are_one_read_after_it() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let gate = Arc::new(tokio::sync::Semaphore::new(0));
    let mut observed = source(&clock, once(signals), &device);
    let (read, held) = (device.reader(), gate.clone());
    let (reading, counted) = (device.clone(), Arc::new(AtomicUsize::new(0)));
    observed.read = Arc::new(move || {
        let value = read();
        let (gate, second) = (held.clone(), reading.reads() == 2);
        counted.fetch_add(1, Ordering::Relaxed);
        Box::pin(async move {
            if second {
                gate.acquire().await.unwrap().forget();
            }
            value.await
        })
    });
    let mut values = observed.values();
    values.next().await.unwrap();

    sender.send(());
    device.wait_for_reads(2).await;
    for _ in 0..5 {
        sender.send(());
    }
    settle().await;
    assert_eq!(device.reads(), 2);
    gate.add_permits(1);
    device.wait_for_reads(3).await;
    settle().await;
    assert_eq!(device.reads(), 3);
}

#[tokio::test]
async fn an_explicit_invalidation_refreshes_equal_data_but_a_safety_read_does_not() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let mut observed = source(&clock, once(signals), &device);
    observed.refresh_on_signal = true;
    observed.safety_interval = Some(Duration::from_millis(20));
    let mut values = observed.values();
    assert_eq!(values.next().await, Ok(Some(0)));
    sender.send(());
    assert_eq!(values.next().await, Ok(Some(0)));
    clock.advance_to_sleep_until(milliseconds(20)).await;
    device.wait_for_reads(3).await;
    device.set(1);
    sender.send(());
    assert_eq!(values.next().await, Ok(Some(1)));
    assert_eq!(device.reads(), 4);
}

#[tokio::test]
async fn an_android_package_signal_gives_subscribers_a_revision_even_when_the_list_is_identical() {
    use crate::observations::{ObservationHub, ObservationMessage, ObservationOpening};

    let (sender, signals) = signal();
    let open = once(signals);
    let mut topic = SignaledDeviceTopic::new(
        "applications",
        None,
        Arc::new(move |_, _| open()),
        Arc::new(ended),
        Arc::new(|_, _| Box::pin(async { Ok(vec!["com.example.app".to_owned()]) })),
    );
    topic.refresh_on_signal = |device| device.namespace() == DeviceNamespace::AndroidEmulator;
    topic.debounce = Duration::ZERO;
    let descriptor = topic.descriptor();
    let device = DeviceId::new(DeviceNamespace::AndroidEmulator, "probe").unwrap();
    let key = ObservationKey::new("applications", Some(device), Default::default());
    let client = ObservationClientIdentity { kind: "test".to_owned(), instance_id: "package-change".to_owned() };
    let hub = ObservationHub::new("probe", Arc::new(FakeRuntimeClock::new(0)));
    let mut subscription = hub
        .subscribe(key.clone(), descriptor.topic_class, None, Box::new(move || (descriptor.make_feed)(key, client)))
        .await
        .unwrap();
    let ObservationOpening::Value { revision, body, .. } = &subscription.opening else {
        panic!("the application list is available on subscribe")
    };
    sender.send(());
    let Some(ObservationMessage::State { revision: next, body: refreshed, .. }) = subscription.messages.next().await
    else {
        panic!("the package change must reach the subscriber")
    };
    assert_eq!(&refreshed, body);
    assert!(next > *revision);
    subscription.close();
    hub.shutdown().await;
}

#[tokio::test]
async fn the_safety_interval_reads_again_without_any_signal() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (_sender, signals) = signal();
    let mut observed = source(&clock, once(signals), &device);
    observed.safety_interval = Some(Duration::from_millis(20));
    let mut values = observed.values();
    assert_eq!(values.next().await, Ok(Some(0)));
    device.set(7);
    clock.advance_to_sleep_until(milliseconds(20)).await;
    assert_eq!(values.next().await, Ok(Some(7)));
}

#[tokio::test]
async fn while_the_signal_source_is_gone_the_safety_interval_still_reads() {
    let never_again = SignaledObservationRetry { initial: NEVER, maximum: NEVER };
    type Source = fn() -> Result<EventStream<()>, ObservationFailure>;
    let sources: [Source; 2] = [|| Ok(ended()), || Err(unavailable("No signal here."))];
    for open in sources {
        let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
        let mut observed = source(&clock, Opens::new().scripted(move |_| open()), &device);
        observed.safety_interval = Some(Duration::from_millis(20));
        observed.signal_retry = never_again;
        let mut values = observed.values();
        assert_eq!(values.next().await, Ok(Some(0)));
        device.set(1);
        clock.advance_to_sleep_until(milliseconds(20)).await;
        assert_eq!(values.next().await, Ok(Some(1)));
    }
}

#[tokio::test]
async fn a_signal_source_that_ends_or_cannot_open_is_opened_again_and_its_signals_read() {
    let (clock, device, opens) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0), Opens::new());
    let (sender, live) = signal();
    let live = Mutex::new(Some(live));
    let signals = opens.scripted(move |attempt| match attempt {
        1 => Ok(ended()),
        2 => Err(unavailable("The Session retired.")),
        _ => locked(&live).take().ok_or(ObservationFailure::Cancelled),
    });
    let mut observed = source(&clock, signals, &device);
    observed.signal_retry =
        SignaledObservationRetry { initial: Duration::from_millis(5), maximum: Duration::from_millis(20) };
    let mut values = observed.values();
    assert_eq!(values.next().await, Ok(Some(0)));

    // Opened before the first read, then again after it ended (5 ms) and after it failed (+10 ms).
    clock.advance_to_sleep_until(milliseconds(5)).await;
    opens.wait_for(2).await;
    clock.advance_to_sleep_until(milliseconds(15)).await;
    opens.wait_for(3).await;
    // The source open again wakes one read for what changed while it was gone.
    device.wait_for_reads(2).await;

    device.set(4);
    sender.send(());
    assert_eq!(values.next().await, Ok(Some(4)));
    // A live source is not opened again, however long it stays quiet.
    clock.advance_by(1_000_000_000);
    settle().await;
    assert_eq!(opens.count(), 3);
}

#[tokio::test]
async fn the_signal_source_is_open_before_the_first_read() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let order = Arc::new(Mutex::new(Vec::new()));
    let (opened, read) = (order.clone(), order.clone());
    let mut observed = source(
        &clock,
        Opens::new().scripted(move |_| {
            locked(&opened).push("signals");
            Ok(silent())
        }),
        &device,
    );
    let reader = device.reader();
    observed.read = Arc::new(move || {
        locked(&read).push("read");
        reader()
    });
    assert_eq!(observed.values().next().await, Ok(Some(0)));
    assert_eq!(*locked(&order), ["signals", "read"]);
}

#[tokio::test]
async fn dropping_the_values_stops_the_reads_and_the_signal_source() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let mut observed = source(&clock, once(signals), &device);
    observed.safety_interval = Some(Duration::from_millis(10));
    let values = observed.values();
    device.wait_for_reads(1).await;
    clock.advance_to_sleep_until(milliseconds(10)).await;
    device.wait_for_reads(2).await;

    drop(values);
    settle().await;
    assert!(sender.is_terminated());
    assert_eq!(clock.pending_sleeps(), 0);
    clock.advance_by(1_000_000_000);
    settle().await;
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn a_recovery_signal_reads_again_only_while_the_last_reading_needs_it() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(-1));
    let (recovered, recoveries) = signal();
    let recoveries = Mutex::new(Some(recoveries));
    let mut observed = source(&clock, once(silent()), &device);
    observed.recoveries = Arc::new(move || locked(&recoveries).take().unwrap_or_else(ended));
    observed.needs_recovery = |value| *value < 0;
    let mut values = observed.values();
    assert_eq!(values.next().await, Ok(Some(-1)));

    device.set(5);
    recovered.send(());
    assert_eq!(values.next().await, Ok(Some(5)));
    assert_eq!(device.reads(), 2);

    // Available now: a recovery signal is not a reason to read.
    recovered.send(());
    settle().await;
    clock.advance_by(1_000_000_000);
    settle().await;
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn a_device_that_comes_back_opens_a_failed_signal_source_without_the_backoff() {
    let (clock, device, opens) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(-1), Opens::new());
    let (recovered, recoveries) = signal();
    let recoveries = Mutex::new(Some(recoveries));
    let signals =
        opens.scripted(|attempt| if attempt == 1 { Err(unavailable("The device is off.")) } else { Ok(silent()) });
    let mut observed = source(&clock, signals, &device);
    observed.signal_retry = SignaledObservationRetry { initial: NEVER, maximum: NEVER };
    observed.recoveries = Arc::new(move || locked(&recoveries).take().unwrap_or_else(ended));
    observed.needs_recovery = |value| *value < 0;
    let mut values = observed.values();
    assert_eq!(values.next().await, Ok(Some(-1)));
    assert_eq!(opens.count(), 1);

    device.set(3);
    recovered.send(());
    assert_eq!(values.next().await, Ok(Some(3)));
    opens.wait_for(2).await;
}

#[tokio::test]
async fn a_device_that_came_back_before_the_retry_wait_began_still_ends_it_at_once() {
    // The relay that opens the source again may start its wait late: the device going away and
    // coming back meanwhile must still cut the backoff.
    let recovery = SignaledObservationRecovery::default();
    let mark = recovery.retry_mark();
    recovery.record(true);
    recovery.record(false);
    recovery.wait_for_retry(mark, std::future::pending()).await;
}

#[tokio::test]
async fn with_no_signal_source_open_the_unsignaled_interval_reads_and_then_only_signals_do() {
    let (clock, device, opens) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0), Opens::new());
    let signals =
        opens.scripted(|attempt| if attempt == 1 { Err(unavailable("The device is locked.")) } else { Ok(silent()) });
    let mut observed = source(&clock, signals, &device);
    observed.unsignaled_interval = Some(Duration::from_millis(5));
    observed.signal_retry =
        SignaledObservationRetry { initial: Duration::from_millis(18), maximum: Duration::from_millis(18) };
    let _values = observed.values();
    clock.wait_for_sleep_until(milliseconds(18)).await;
    for tick in 1..=3 {
        clock.wait_for_sleep_until(tick * milliseconds(5)).await;
        assert_eq!(device.reads() as u64, tick);
        clock.advance_by(milliseconds(5));
    }
    clock.wait_for_sleep_until(milliseconds(20)).await;
    assert_eq!((device.reads(), opens.count()), (4, 1));

    // At 18 ms the retry opens the source and causes one catch-up read; the next timer is the
    // safety interval, not the 5 ms cadence.
    clock.advance_to(milliseconds(18));
    clock.wait_for_sleep_until(milliseconds(18) + 3_600_000_000_000).await;
    assert_eq!((device.reads(), opens.count()), (5, 2));
    clock.advance_by(milliseconds(500));
    settle().await;
    assert_eq!(device.reads(), 5);
}

#[tokio::test]
async fn a_source_that_signals_every_frame_is_read_no_faster_than_the_minimum_spacing() {
    let (clock, device) = (Arc::new(FakeRuntimeClock::new(0)), Device::new(0));
    let (sender, signals) = signal();
    let mut observed = source(&clock, once(signals), &device);
    observed.debounce = Duration::from_millis(1);
    observed.minimum_read_spacing = Duration::from_millis(50);
    let _values = observed.values();
    device.wait_for_reads(1).await;

    // A burst right after the first read waits for the debounce, then for the spacing counted from
    // that read's start.
    sender.send(());
    clock.advance_to_sleep_until(milliseconds(1)).await;
    clock.wait_for_sleep_until(milliseconds(50)).await;
    for _ in 0..8 {
        sender.send(());
    }
    settle().await;
    clock.advance_to(milliseconds(49));
    settle().await;
    assert_eq!(device.reads(), 1);
    clock.advance_to(milliseconds(50));
    device.wait_for_reads(2).await;

    // A signal right after the second read cannot cause the third before 100 ms.
    settle().await;
    sender.send(());
    clock.advance_to_sleep_until(milliseconds(51)).await;
    clock.wait_for_sleep_until(milliseconds(100)).await;
    assert_eq!(device.reads(), 2);
    clock.advance_to(milliseconds(100));
    device.wait_for_reads(3).await;
}

#[tokio::test]
async fn a_failed_read_is_an_unavailable_reading_and_a_key_without_a_device_is_refused() {
    let topic: SignaledDeviceTopic<String> = SignaledDeviceTopic::new(
        "probe",
        Some(NEVER),
        Arc::new(|_, _| Box::pin(async { Ok(ended()) })),
        Arc::new(ended),
        Arc::new(|_, _| Box::pin(async { Err(unavailable("The device is off.")) })),
    );
    let descriptor = topic.descriptor();
    let client = || ObservationClientIdentity { kind: "test".to_owned(), instance_id: "signaled".to_owned() };
    let Err(ObservationFailure::Trail(refused)) =
        (descriptor.make_feed)(ObservationKey::topic("probe"), client()).await
    else {
        panic!("a key without a device is refused")
    };
    assert_eq!(refused.message, "The probe topic needs a device.");

    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "probe").unwrap();
    let key = ObservationKey::new("probe", Some(device_id), Default::default());
    let feed = (descriptor.make_feed)(key, client()).await.unwrap_or_else(|_| panic!("the topic opens"));
    let (bodies, mut received) = event_stream(Buffering::Unbounded);
    let _running = OwnedTask::spawn(async move {
        let emitter = ObservationEmitter::new(move |body| {
            bodies.send(body);
            Box::pin(async {})
        });
        feed.run(emitter).await
    });
    let first: serde_json::Value = serde_json::from_slice(&received.next().await.unwrap()).unwrap();
    assert_eq!(first["state"], "unavailable");
    assert_eq!(first["error"]["message"], "The device is off.");
    assert_eq!(first["error"]["correlationId"], "observation");
}
