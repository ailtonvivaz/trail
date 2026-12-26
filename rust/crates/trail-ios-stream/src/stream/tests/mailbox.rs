use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use bytes::Bytes;
use trail_base::TrailErrorCode;
use trail_base::testing::FakeRuntimeClock;
use trail_runtime::{DevicePhysicalOrientation, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamLimits, ScreenStreamProducerStatistics, ScreenStreamStatistics,
    ScreenStreamSubscriberStatistics, ScreenStreamTerminalDisposition,
};

use crate::stream::BoundedScreenStreamMailbox;
use crate::test_support::geometry;

use ScreenStreamChunkKind::{Configuration, Delta, Keyframe};

fn chunk(kind: ScreenStreamChunkKind, sequence: u64, byte_count: usize) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        kind,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        sequence,
        geometry(100.0, 200.0, 2.0, DevicePhysicalOrientation::Portrait),
        Bytes::from(vec![sequence as u8; byte_count]),
    )
    .unwrap()
}

fn offer(mailbox: &BoundedScreenStreamMailbox, kind: ScreenStreamChunkKind, sequence: u64, byte_count: usize) {
    mailbox.offer(ScreenStreamEvent::Chunk(chunk(kind, sequence, byte_count)));
}

fn counting() -> (BoundedScreenStreamMailbox, Arc<AtomicUsize>) {
    let count = Arc::new(AtomicUsize::new(0));
    let counted = count.clone();
    let mailbox = BoundedScreenStreamMailbox::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
    });
    (mailbox, count)
}

async fn next(mailbox: &BoundedScreenStreamMailbox) -> EncodedScreenChunk {
    match mailbox.next().await.unwrap() {
        Some(ScreenStreamEvent::Chunk(chunk)) => chunk,
        other => panic!("expected an encoded chunk, got {other:?}"),
    }
}

async fn next_is(mailbox: &BoundedScreenStreamMailbox, kind: ScreenStreamChunkKind, sequence: u64) {
    let chunk = next(mailbox).await;
    assert_eq!((chunk.kind, chunk.sequence), (kind, sequence));
}

/// Configuration 1 and keyframe 2, both consumed.
async fn synchronize(mailbox: &BoundedScreenStreamMailbox) {
    offer(mailbox, Configuration, 1, 32);
    offer(mailbox, Keyframe, 2, 128);
    next_is(mailbox, Configuration, 1).await;
    next_is(mailbox, Keyframe, 2).await;
}

#[tokio::test]
async fn configuration_and_idr_form_one_ordered_synchronization_point() {
    let (mailbox, requests) = counting();
    offer(&mailbox, Configuration, 1, 32);
    assert_eq!(requests.load(Ordering::SeqCst), 1);
    // Waiting for the IDR, an explicit request still reaches the producer.
    mailbox.request_keyframe();
    assert_eq!(requests.load(Ordering::SeqCst), 2);
    offer(&mailbox, Keyframe, 2, 128);
    next_is(&mailbox, Configuration, 1).await;
    next_is(&mailbox, Keyframe, 2).await;
    mailbox.request_keyframe();
    assert_eq!(requests.load(Ordering::SeqCst), 3);
}

#[tokio::test]
async fn a_request_while_awaiting_delivers_a_synchronization_point() {
    let (mailbox, requests) = counting();
    synchronize(&mailbox).await;
    mailbox.await_next_synchronization_point();
    let before = requests.load(Ordering::SeqCst);
    mailbox.request_keyframe();
    assert_eq!(requests.load(Ordering::SeqCst), before + 1);
    offer(&mailbox, Keyframe, 3, 128);
    assert_eq!(next(&mailbox).await.kind, Configuration);
    assert_eq!(next(&mailbox).await.kind, Keyframe);
}

#[tokio::test]
async fn a_synchronized_subscriber_still_receives_contiguous_configuration_and_idr() {
    let (mailbox, _) = counting();
    mailbox.offer_synchronization_point(chunk(Configuration, 1, 32), chunk(Keyframe, 2, 128));
    next(&mailbox).await;
    next(&mailbox).await;
    mailbox.offer_synchronization_point(chunk(Configuration, 3, 32), chunk(Keyframe, 4, 128));
    next_is(&mailbox, Configuration, 3).await;
    next_is(&mailbox, Keyframe, 4).await;
}

#[tokio::test]
async fn a_slow_consumer_drops_stale_deltas_and_resumes_from_configuration_and_idr() {
    let (mailbox, requests) = counting();
    synchronize(&mailbox).await;
    assert_eq!(requests.load(Ordering::SeqCst), 1);
    for sequence in 3..=12 {
        offer(&mailbox, Delta, sequence, 16);
    }
    assert_eq!(requests.load(Ordering::SeqCst), 2);
    offer(&mailbox, Keyframe, 13, 128);
    next_is(&mailbox, Configuration, 1).await;
    next_is(&mailbox, Keyframe, 13).await;
}

#[tokio::test]
async fn byte_pressure_recovers_with_a_keyframe() {
    let (mailbox, requests) = counting();
    synchronize(&mailbox).await;
    for sequence in 3..=7 {
        offer(&mailbox, Delta, sequence, 220_000);
    }
    assert_eq!(requests.load(Ordering::SeqCst), 2);
    offer(&mailbox, Keyframe, 8, 128);
    assert_eq!(next(&mailbox).await.kind, Configuration);
    assert_eq!(next(&mailbox).await.kind, Keyframe);
}

#[tokio::test]
async fn cancellation_terminates_a_pending_or_future_next_exactly_once() {
    let (mailbox, _) = counting();
    let (terminal, ()) = tokio::join!(mailbox.next(), async {
        mailbox.cancel();
        mailbox.cancel();
    });
    assert_eq!(terminal, Ok(None));
    assert_eq!(mailbox.next().await, Ok(None));
    offer(&mailbox, Delta, 1, 16);
    assert_eq!(mailbox.next().await, Ok(None));
}

#[tokio::test]
async fn a_waiting_consumer_receives_an_offered_event() {
    let (mailbox, _) = counting();
    let statistics = ScreenStreamEvent::Statistics(Box::new(ScreenStreamStatistics {
        sampled_at_monotonic_nanoseconds: 10,
        epoch: ScreenStreamEpoch::new(1).unwrap(),
        producer: ScreenStreamProducerStatistics {
            captured_frame_count: 1,
            encoded_frame_count: 1,
            keyframe_count: 1,
            encoded_byte_count: 128,
            ..Default::default()
        },
        subscriber: ScreenStreamSubscriberStatistics::default(),
        transport: Default::default(),
    }));
    let (received, ()) = tokio::join!(mailbox.next(), async { mailbox.offer(statistics.clone()) });
    assert_eq!(received, Ok(Some(statistics)));
    mailbox.cancel();
}

#[tokio::test]
async fn metrics_stay_bounded_and_gauges_are_zero_on_close() {
    let clock = Arc::new(FakeRuntimeClock::new(100));
    let requests = Arc::new(AtomicUsize::new(0));
    let counted = requests.clone();
    let mailbox = BoundedScreenStreamMailbox::with(
        None,
        clock.clone(),
        Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
        }),
        Arc::new(|| {}),
    );
    offer(&mailbox, Configuration, 1, 32);
    clock.advance_by(20);
    offer(&mailbox, Keyframe, 2, 128);
    clock.advance_by(10);
    next(&mailbox).await;
    clock.advance_by(10);
    next(&mailbox).await;
    for sequence in 3..=12 {
        offer(&mailbox, Delta, sequence, 16);
    }
    assert_eq!(requests.load(Ordering::SeqCst), 2);
    offer(&mailbox, Keyframe, 13, 128);
    let live = mailbox.metrics_diagnostics();
    assert_eq!(live.statistics.dropped_frame_count, 10);
    assert_eq!(live.statistics.resynchronization_count, 1);
    assert_eq!(live.statistics.buffered_chunk_count, 2);
    assert_eq!(live.statistics.buffered_byte_count, 160);
    assert_eq!(live.statistics.awaiting_keyframe_count, 0);
    assert_eq!(live.statistics.queue_nanoseconds.sample_count, 2);
    assert_eq!(live.statistics.queue_nanoseconds.maximum_nanoseconds, 20);
    assert_eq!(live.statistics.first_synchronization_point_nanoseconds.sample_count, 1);
    assert_eq!(live.statistics.first_synchronization_point_nanoseconds.maximum_nanoseconds, 20);
    assert!(live.maximum_buffered_chunk_count <= ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS as u64);
    assert!(live.maximum_buffered_byte_count <= ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES as u64);
    mailbox.cancel();
    let closed = mailbox.metrics_diagnostics();
    assert_eq!(closed.statistics.buffered_chunk_count, 0);
    assert_eq!(closed.statistics.buffered_byte_count, 0);
    assert_eq!(closed.statistics.awaiting_keyframe_count, 0);
    assert_eq!(closed.maximum_buffered_chunk_count, live.maximum_buffered_chunk_count);
    assert_eq!(closed.maximum_buffered_byte_count, live.maximum_buffered_byte_count);
}

async fn assert_subscriber_terminal(mailbox: &BoundedScreenStreamMailbox) {
    let terminal = mailbox.next().await.expect_err("a terminal");
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::SubscriberFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::HostTransportUnavailable);
}

#[tokio::test]
async fn an_oversized_idr_terminates() {
    let (mailbox, _) = counting();
    offer(&mailbox, Configuration, 1, 32);
    offer(&mailbox, Keyframe, 2, ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES + 1);
    assert_subscriber_terminal(&mailbox).await;
}

#[tokio::test]
async fn a_keyframe_without_configuration_terminates() {
    let (mailbox, _) = counting();
    offer(&mailbox, Keyframe, 1, 64);
    assert_subscriber_terminal(&mailbox).await;
}
