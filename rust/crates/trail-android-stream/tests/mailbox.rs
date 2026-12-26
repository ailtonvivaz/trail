//! The bounded mailbox of one stream subscriber.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use bytes::Bytes;
use futures_util::FutureExt as _;
use trail_android_stream::AndroidBoundedScreenStreamMailbox;
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamTerminal,
};

fn chunk(kind: ScreenStreamChunkKind, sequence: u64, bytes: usize) -> EncodedScreenChunk {
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(100, 200).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap();
    EncodedScreenChunk::new(
        kind,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::AnnexB,
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        sequence,
        geometry,
        Bytes::from(vec![sequence as u8; bytes]),
    )
    .unwrap()
}

fn configuration(sequence: u64) -> EncodedScreenChunk {
    chunk(ScreenStreamChunkKind::Configuration, sequence, 16)
}

fn keyframe(sequence: u64) -> EncodedScreenChunk {
    chunk(ScreenStreamChunkKind::Keyframe, sequence, 64)
}

fn encoded(delivery: Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>) -> EncodedScreenChunk {
    match delivery.unwrap() {
        Some(ScreenStreamEvent::Chunk(chunk)) => chunk,
        other => panic!("expected an encoded chunk, got {other:?}"),
    }
}

fn mailbox() -> AndroidBoundedScreenStreamMailbox {
    AndroidBoundedScreenStreamMailbox::with_default_limits(Arc::new(|| {}))
}

#[tokio::test]
async fn a_slow_subscriber_is_bounded_and_recovers_from_configuration_plus_idr() {
    let requests = Arc::new(AtomicUsize::new(0));
    let counted = requests.clone();
    let mailbox = AndroidBoundedScreenStreamMailbox::with_default_limits(Arc::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
    }));
    mailbox.request_keyframe();
    mailbox.offer_synchronization_point(configuration(1), keyframe(2));
    encoded(mailbox.next().await);
    encoded(mailbox.next().await);
    assert_eq!(requests.load(Ordering::SeqCst), 1);

    for sequence in 3..=11 {
        mailbox.offer(ScreenStreamEvent::Chunk(chunk(ScreenStreamChunkKind::Delta, sequence, 8)));
    }
    assert_eq!(requests.load(Ordering::SeqCst), 2);

    let next_configuration = configuration(12);
    mailbox.offer_synchronization_point(next_configuration.clone(), keyframe(13));
    let delivered_configuration = encoded(mailbox.next().await);
    let delivered_keyframe = encoded(mailbox.next().await);
    assert_eq!(delivered_configuration, next_configuration);
    assert_eq!(delivered_keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(delivered_keyframe.sequence, 13);
    assert_eq!(delivered_configuration.sequence + 1, delivered_keyframe.sequence);
    let statistics = mailbox.statistics_snapshot();
    assert_eq!(statistics.buffered_chunk_count, 0);
    assert_eq!(statistics.resynchronization_count, 2);
    assert_eq!(statistics.dropped_frame_count, 9);
}

#[tokio::test]
async fn a_keyframe_whose_configuration_already_left_survives_the_next_synchronization_point() {
    let mailbox = mailbox();
    // Two encoder restarts back to back: the consumer takes the first configuration, then the second
    // restart begins before it reads the IDR.
    mailbox.offer_synchronization_point(configuration(1), keyframe(2));
    assert_eq!(encoded(mailbox.next().await).sequence, 1);
    mailbox.await_next_synchronization_point();
    mailbox.offer_synchronization_point(configuration(3), keyframe(4));
    // Checked before reading, so a lost keyframe fails here instead of waiting forever.
    assert_eq!(mailbox.statistics_snapshot().buffered_chunk_count, 3);

    let mut order = Vec::new();
    for _ in 0..3 {
        let chunk = encoded(mailbox.next().await);
        order.push((chunk.kind, chunk.sequence));
    }

    assert_eq!(
        order,
        [
            (ScreenStreamChunkKind::Keyframe, 2),
            (ScreenStreamChunkKind::Configuration, 3),
            (ScreenStreamChunkKind::Keyframe, 4),
        ]
    );
}

#[tokio::test]
async fn a_pending_consumer_handed_the_configuration_still_gets_its_keyframe_across_a_resync() {
    let mailbox = mailbox();
    let mut first = mailbox.next();
    assert!((&mut first).now_or_never().is_none());

    mailbox.offer_synchronization_point(configuration(1), keyframe(2));
    assert_eq!(encoded(first.await).sequence, 1);
    mailbox.request_keyframe();

    assert_eq!(mailbox.statistics_snapshot().buffered_chunk_count, 1);
    assert_eq!(encoded(mailbox.next().await).sequence, 2);
}

#[tokio::test]
async fn cancellation_resumes_a_pending_consumer_exactly_once() {
    let mailbox = mailbox();
    let mut pending = mailbox.next();
    assert!((&mut pending).now_or_never().is_none());

    mailbox.cancel();
    mailbox.cancel();

    assert_eq!(pending.await.unwrap(), None);
    assert_eq!(mailbox.next().await.unwrap(), None);
}
