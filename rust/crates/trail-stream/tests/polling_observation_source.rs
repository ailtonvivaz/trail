use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use futures_util::StreamExt;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_stream::PollingObservationSource;

const INTERVAL: Duration = Duration::from_millis(1);
const STEP: u64 = 1_000_000;

/// Answers each read with the next scripted value, then repeats the last one.
fn scripted(
    values: &'static [i32],
    clock: &Arc<FakeRuntimeClock>,
) -> (Arc<AtomicUsize>, PollingObservationSource<i32>) {
    let reads = Arc::new(AtomicUsize::new(0));
    let counter = reads.clone();
    let source = PollingObservationSource::new(INTERVAL, move || {
        let index = counter.fetch_add(1, Ordering::SeqCst);
        async move { Ok(values[index.min(values.len() - 1)]) }
    })
    .with_clock(clock.clone());
    (reads, source)
}

#[tokio::test]
async fn nothing_is_read_until_the_stream_is_consumed_and_only_on_demand_after_that() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let (reads, source) = scripted(&[1, 2, 3], &clock);

    let mut stream = source.values();
    assert_eq!(reads.load(Ordering::SeqCst), 0);

    assert_eq!(stream.next().await, Some(Ok(1)));
    assert_eq!(reads.load(Ordering::SeqCst), 1);
    assert_eq!(clock.pending_sleeps(), 0);
}

#[tokio::test]
async fn the_first_element_is_the_current_value_and_later_ones_only_changes() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let (reads, source) = scripted(&[1, 1, 2, 2, 2, 3], &clock);
    let consumer = tokio::spawn(source.values().take(3).collect::<Vec<_>>());

    for tick in 1..=5 {
        clock.advance_to_sleep_until(tick * STEP).await;
    }

    assert_eq!(consumer.await.unwrap(), [Ok(1), Ok(2), Ok(3)]);
    assert_eq!(reads.load(Ordering::SeqCst), 6);
}

#[tokio::test]
async fn dropping_the_consumer_ends_the_loop() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let (_, source) = scripted(&[1], &clock);
    let consumer = tokio::spawn(source.values().count());

    clock.wait_for_pending_sleeps(1).await;
    consumer.abort();

    assert!(consumer.await.unwrap_err().is_cancelled());
    assert_eq!(clock.pending_sleeps(), 0);
}

#[tokio::test]
async fn a_failing_read_ends_the_stream_with_its_error() {
    let failure = TrailError::new(TrailErrorCode::DeviceNotReady, "not booted");
    let thrown = failure.clone();
    let source = PollingObservationSource::<i32>::new(INTERVAL, move || {
        let failure = thrown.clone();
        async move { TrailResult::Err(failure) }
    });

    let values: Vec<_> = source.values().collect().await;
    assert_eq!(values, [Err(failure)]);
}
