//! The screen stream writer's bounded mailbox and the sequencer in front of it: backpressure,
//! the byte bound, oversized elements, finishing, aborting, statistics and text order.

use std::sync::Arc;
use std::time::Duration;

use hyper::body::Bytes;
use tokio::sync::mpsc;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_daemon::transport::{DaemonScreenStreamOutboundMailbox, DaemonScreenStreamOutboundSequencer};
use trail_daemon::wire::{DaemonScreenStreamOutbound, ScreenStreamWireCodec};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamFormat};

fn counted(
    capacity: usize,
    maximum_buffered_bytes: usize,
    maximum_element_bytes: Option<usize>,
    byte_count: impl Fn(&usize) -> usize + Send + Sync + 'static,
    maximum_waiting_senders: usize,
) -> Arc<DaemonScreenStreamOutboundMailbox<usize>> {
    Arc::new(DaemonScreenStreamOutboundMailbox::new(
        capacity,
        maximum_buffered_bytes,
        maximum_element_bytes,
        byte_count,
        |_| 0,
        maximum_waiting_senders,
        ContinuousRuntimeClock::shared(),
    ))
}

fn ones(maximum_waiting_senders: usize) -> Arc<DaemonScreenStreamOutboundMailbox<usize>> {
    counted(1, 1, None, |_| 1, maximum_waiting_senders)
}

fn sized(maximum_waiting_senders: usize) -> Arc<DaemonScreenStreamOutboundMailbox<usize>> {
    counted(1, 1, Some(2), |element| *element, maximum_waiting_senders)
}

async fn until_pending_sends<Element: Send>(mailbox: &DaemonScreenStreamOutboundMailbox<Element>, count: u64) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while mailbox.statistics_snapshot().pending_send_count < count {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the producers never parked");
}

fn outbound_bytes(message: &DaemonScreenStreamOutbound) -> usize {
    match message {
        DaemonScreenStreamOutbound::Text { text, .. } => text.len(),
        DaemonScreenStreamOutbound::Binary(segments) => segments.byte_count(),
        DaemonScreenStreamOutbound::BinarySynchronizationPoint { configuration, keyframe } => {
            configuration.byte_count() + keyframe.byte_count()
        }
    }
}

fn outbound_media(message: &DaemonScreenStreamOutbound) -> usize {
    match message {
        DaemonScreenStreamOutbound::Text { .. } => 0,
        DaemonScreenStreamOutbound::Binary(_) => 1,
        DaemonScreenStreamOutbound::BinarySynchronizationPoint { .. } => 2,
    }
}

#[tokio::test]
async fn a_producer_at_the_one_element_bound_waits_for_the_writer_instead_of_losing_the_connection() {
    let mailbox = ones(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    assert!(mailbox.send(1).await);
    // A burst: the second element arrives while the first is still buffered.
    let burst = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;

    assert_eq!(mailbox.next().await, Some(1));
    assert!(burst.await.unwrap());
    mailbox.did_write();
    assert_eq!(mailbox.next().await, Some(2));
    mailbox.did_write();
    mailbox.finish();
    assert_eq!(mailbox.next().await, None);
}

#[tokio::test]
async fn waiting_producers_are_bounded_and_released_by_an_abort() {
    let mailbox = ones(1);
    assert!(mailbox.send(1).await);
    let waiting = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;
    // One more than the bound is refused at once.
    assert!(!mailbox.send(3).await);

    mailbox.abort();
    assert!(!waiting.await.unwrap());
}

#[tokio::test]
async fn an_oversized_element_never_enters_the_buffer_it_waits_for_the_writer() {
    let mailbox = sized(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    // Too large for the buffer: it waits for the writer itself, and finishing refuses it.
    let oversized = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;
    mailbox.finish();
    assert!(!oversized.await.unwrap());
    assert_eq!(mailbox.next().await, None);
}

#[tokio::test]
async fn a_client_that_stops_reading_never_makes_the_mailbox_hold_more_than_its_byte_bound() {
    let bound = 100;
    let mailbox = counted(4, bound, Some(4 * bound), |element| *element, 2);
    // The writer is stuck on a write the slow client never accepts.
    assert!(mailbox.send(60).await);
    assert_eq!(mailbox.next().await, Some(60));

    // Deltas fill the buffer up to its byte bound; the next ones wait for room.
    assert!(mailbox.send(40).await);
    assert!(mailbox.send(50).await);
    let waiting_delta = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(60).await }
    });
    let waiting_keyframe = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(300).await }
    });
    until_pending_sends(&mailbox, 2).await;
    // Producers beyond the waiting bound are refused instead of queued.
    assert!(!mailbox.send(70).await);

    let stalled = mailbox.statistics_snapshot();
    assert!(stalled.buffered_byte_count <= bound as u64);
    assert_eq!(stalled.buffered_element_count, 2);

    // Reading both buffered deltas frees enough room for the waiting delta.
    mailbox.did_write();
    let mut delivered = Vec::new();
    let mut waiting_delta = Some(waiting_delta);
    while delivered.len() < 4 {
        let Some(element) = mailbox.next().await else { break };
        delivered.push(element);
        if delivered.len() == 2 {
            // Wait for the delta to enter the buffer before next() can park the writer and let
            // the oversized keyframe go straight to it.
            assert!(waiting_delta.take().unwrap().await.unwrap());
        }
        assert!(mailbox.statistics_snapshot().buffered_byte_count <= bound as u64);
        mailbox.did_write();
    }
    assert_eq!(delivered, vec![40, 50, 60, 300]);
    assert!(waiting_keyframe.await.unwrap());
    mailbox.finish();
    assert_eq!(mailbox.next().await, None);
}

#[tokio::test]
async fn an_oversized_element_behind_a_queued_delta_is_delivered_once_the_writer_parks() {
    let mailbox = sized(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    assert!(mailbox.send(1).await);
    let oversized = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;

    // The writer takes the queued delta: the oversized element keeps waiting.
    assert_eq!(mailbox.next().await, Some(1));
    for _ in 0..20 {
        tokio::task::yield_now().await;
    }
    assert_eq!(mailbox.statistics_snapshot().pending_send_count, 1);
    mailbox.did_write();

    // The writer parks: the oversized element is handed over directly.
    assert_eq!(mailbox.next().await, Some(2));
    assert!(oversized.await.unwrap());
    mailbox.did_write();
    mailbox.finish();
    assert_eq!(mailbox.next().await, None);
}

#[tokio::test]
async fn finishing_releases_an_oversized_waiter_that_outlived_a_queued_delta() {
    let mailbox = sized(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    assert!(mailbox.send(1).await);
    let oversized = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;
    assert_eq!(mailbox.next().await, Some(1));
    mailbox.did_write();
    mailbox.finish();
    assert!(!oversized.await.unwrap());
}

#[tokio::test]
async fn the_waiter_bound_still_holds_while_an_oversized_element_waits() {
    let mailbox = sized(1);
    assert!(mailbox.send(1).await);
    let oversized = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;
    assert!(!mailbox.send(1).await);
    mailbox.abort();
    assert!(!oversized.await.unwrap());
}

fn chunk(sequence: u64, payload: &'static [u8]) -> EncodedScreenChunk {
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 160.0, 320.0).unwrap(),
        Some(ScreenPixelSize::new(320, 640).unwrap()),
        2.0,
        None,
        None,
        None,
    )
    .unwrap();
    EncodedScreenChunk::new(
        ScreenStreamChunkKind::Delta,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(7).unwrap(),
        sequence,
        13,
        geometry,
        Bytes::from_static(payload),
    )
    .unwrap()
}

#[tokio::test]
async fn transport_statistics_are_bounded_snapshots_of_the_queue_and_acknowledged_writes() {
    let clock = Arc::new(FakeRuntimeClock::new(10));
    let mailbox = DaemonScreenStreamOutboundMailbox::new(
        1,
        1_024,
        None,
        outbound_bytes,
        outbound_media,
        DaemonScreenStreamOutboundMailbox::<DaemonScreenStreamOutbound>::DEFAULT_MAXIMUM_WAITING_SENDERS,
        clock.clone() as SharedClock,
    );
    mailbox.set_active_stream_task_count(4);
    let segments = ScreenStreamWireCodec::encode_segments(&chunk(1, &[0x01, 0x02]), false, false).unwrap();
    assert!(mailbox.send(DaemonScreenStreamOutbound::Binary(segments.clone())).await);
    clock.advance_by(5);
    assert!(mailbox.next().await.is_some());
    clock.advance_by(7);
    mailbox.did_write();

    let snapshot = mailbox.statistics_snapshot();
    assert_eq!(snapshot.written_media_count, 1);
    assert_eq!(snapshot.written_media_byte_count, segments.byte_count() as u64);
    assert_eq!(snapshot.buffered_element_count, 0);
    assert_eq!(snapshot.buffered_byte_count, 0);
    assert_eq!(snapshot.write_in_flight_count, 0);
    assert_eq!(snapshot.pending_send_count, 0);
    assert_eq!(snapshot.active_stream_task_count, 4);
    assert_eq!(snapshot.queue_nanoseconds.sample_count, 1);
    assert_eq!(snapshot.queue_nanoseconds.total_nanoseconds, 5);
    assert_eq!(snapshot.queue_nanoseconds.cumulative_bucket_counts.len(), 15);
    assert_eq!(snapshot.write_nanoseconds.sample_count, 1);
    assert_eq!(snapshot.write_nanoseconds.total_nanoseconds, 7);
    assert_eq!(snapshot.write_nanoseconds.cumulative_bucket_counts.len(), 15);
}

#[tokio::test]
async fn an_abort_drops_buffered_media_and_releases_a_draining_producer_without_a_writer() {
    let mailbox = ones(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    assert!(mailbox.send(1).await);
    let draining = tokio::spawn({
        let mailbox = mailbox.clone();
        async move {
            mailbox.finish_and_wait().await;
            true
        }
    });
    tokio::task::yield_now().await;

    mailbox.abort();
    assert!(draining.await.unwrap());
    assert_eq!(mailbox.next().await, None);
    assert!(!mailbox.send(2).await);
}

#[tokio::test]
async fn a_producer_that_stops_waiting_no_longer_counts_against_the_bound() {
    let mailbox = ones(1);
    assert!(mailbox.send(1).await);
    let abandoned = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(2).await }
    });
    until_pending_sends(&mailbox, 1).await;
    abandoned.abort();
    let _ = abandoned.await;
    assert_eq!(mailbox.statistics_snapshot().pending_send_count, 0);

    let next = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.send(3).await }
    });
    until_pending_sends(&mailbox, 1).await;
    assert_eq!(mailbox.next().await, Some(1));
    assert!(next.await.unwrap());
    mailbox.did_write();
    assert_eq!(mailbox.next().await, Some(3));
}

#[tokio::test]
async fn a_writer_that_stops_waiting_leaves_later_elements_to_the_next_writer() {
    let mailbox = ones(DaemonScreenStreamOutboundMailbox::<usize>::DEFAULT_MAXIMUM_WAITING_SENDERS);
    let parked = tokio::spawn({
        let mailbox = mailbox.clone();
        async move { mailbox.next().await }
    });
    tokio::task::yield_now().await;
    parked.abort();
    let _ = parked.await;

    assert!(mailbox.send(1).await);
    assert_eq!(mailbox.statistics_snapshot().buffered_element_count, 1);
    assert_eq!(mailbox.next().await, Some(1));
}

fn sequenced_text(sequence: u64, kind: &str) -> DaemonScreenStreamOutbound {
    DaemonScreenStreamOutbound::Text {
        text: format!(r#"{{"type":"{kind}","sequence":{sequence},"streamId":"stream-1"}}"#),
        terminal: false,
    }
}

fn text_sequence(message: &DaemonScreenStreamOutbound) -> u64 {
    let DaemonScreenStreamOutbound::Text { text, .. } = message else { panic!("expected a text event") };
    serde_json::from_str::<serde_json::Value>(text).unwrap()["sequence"].as_u64().unwrap()
}

#[tokio::test]
async fn the_outbound_sequencer_repairs_producer_inversion_and_aborts_sequence_gaps() {
    let mailbox = Arc::new(DaemonScreenStreamOutboundMailbox::new(
        4,
        4_096,
        None,
        outbound_bytes,
        |_| 0,
        DaemonScreenStreamOutboundMailbox::<DaemonScreenStreamOutbound>::DEFAULT_MAXIMUM_WAITING_SENDERS,
        ContinuousRuntimeClock::shared(),
    ));
    let (pending_sender, mut pending) = mpsc::unbounded_channel();
    let sequencer = Arc::new(DaemonScreenStreamOutboundSequencer::new(mailbox.clone(), move |sequence| {
        let _ = pending_sender.send(sequence);
    }));

    let second = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(sequenced_text(2, "stream.statistics")).await }
    });
    assert_eq!(pending.recv().await, Some(2));
    assert_eq!(sequencer.pending_text_sequences(), vec![2]);

    assert!(sequencer.send(sequenced_text(1, "stream.opened")).await);
    assert!(second.await.unwrap());
    assert_eq!(text_sequence(&mailbox.next().await.unwrap()), 1);
    mailbox.did_write();
    assert_eq!(text_sequence(&mailbox.next().await.unwrap()), 2);
    mailbox.did_write();

    let gap = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(sequenced_text(4, "stream.closed")).await }
    });
    assert_eq!(pending.recv().await, Some(4));
    assert_eq!(sequencer.pending_text_sequences(), vec![4]);
    sequencer.abort();
    assert!(!gap.await.unwrap());
    assert!(sequencer.pending_text_sequences().is_empty());
    assert_eq!(mailbox.next().await, None);
}
