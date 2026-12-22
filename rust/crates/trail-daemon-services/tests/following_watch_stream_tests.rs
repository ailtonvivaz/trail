use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_daemon_services::FollowingWatchStream;
use trail_runtime::ScreenStreamEpoch;
use trail_stream::{
    ScreenStream, ScreenStreamEvent, ScreenStreamProducerStatistics, ScreenStreamStatistics,
    ScreenStreamSubscriberStatistics, ScreenStreamTerminal, ScreenStreamTransportStatistics,
};

fn statistics(frames: u64) -> ScreenStreamEvent {
    ScreenStreamEvent::Statistics(Box::new(ScreenStreamStatistics {
        sampled_at_monotonic_nanoseconds: frames,
        epoch: ScreenStreamEpoch::new(1).unwrap(),
        producer: ScreenStreamProducerStatistics {
            captured_frame_count: frames,
            encoded_frame_count: frames,
            keyframe_count: 1,
            encoded_byte_count: 128,
            ..Default::default()
        },
        subscriber: ScreenStreamSubscriberStatistics::default(),
        transport: ScreenStreamTransportStatistics::default(),
    }))
}

/// One watched stretch: hands out its events, then ends (or fails), and records its close.
struct FakeStretch {
    stream: ScreenStream,
    closed: Arc<AtomicBool>,
}

impl FakeStretch {
    fn new(generation: u64, events: Vec<ScreenStreamEvent>, failure: Option<ScreenStreamTerminal>) -> Self {
        let events = Arc::new(Mutex::new(VecDeque::from(events)));
        let closed = Arc::new(AtomicBool::new(false));
        let closing = closed.clone();
        let stream = ScreenStream::new(
            format!("stretch-{generation}"),
            DeviceId::new(DeviceNamespace::IosSimulator, "example").unwrap(),
            format!("session-{generation}"),
            generation,
            move || {
                let event = events.lock().unwrap().pop_front();
                let outcome = match (event, &failure) {
                    (Some(event), _) => Ok(Some(event)),
                    (None, Some(failure)) => Err(failure.clone()),
                    (None, None) => Ok(None),
                };
                async move { outcome }
            },
            || {},
            move || {
                closing.store(true, Ordering::SeqCst);
                async {}
            },
        );
        Self { stream, closed }
    }
}

#[tokio::test]
async fn a_watched_stretch_that_ends_is_replaced_by_the_next_one_on_the_same_stream() {
    let first = FakeStretch::new(1, vec![statistics(1)], None);
    let second = FakeStretch::new(2, vec![statistics(2)], None);
    let opens = Arc::new(AtomicUsize::new(0));
    let (counted, next) = (opens.clone(), Arc::new(Mutex::new(Some(second.stream))));
    let stream = FollowingWatchStream::make(
        first.stream,
        Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
            let stretch = next.lock().unwrap().take();
            Box::pin(async move {
                stretch.ok_or_else(|| {
                    TrailError::new(TrailErrorCode::ProtocolMismatch, "No more stretches.").retryable(false)
                })
            })
        }),
    );

    assert_eq!(stream.next().await.unwrap(), Some(statistics(1)));
    assert_eq!(stream.next().await.unwrap(), Some(statistics(2)));
    let terminal = stream.next().await.unwrap_err();
    assert_eq!(terminal.error.code, TrailErrorCode::ProtocolMismatch);
    assert!(first.closed.load(Ordering::SeqCst));
    assert!(second.closed.load(Ordering::SeqCst));
    assert_eq!(opens.load(Ordering::SeqCst), 2);
    stream.close().await;
}

#[tokio::test]
async fn a_stretch_failing_without_a_retry_ends_the_stream_and_opens_nothing_more() {
    let failure = TrailError::new(TrailErrorCode::ProtocolMismatch, "Bad frame.").retryable(false);
    let first = FakeStretch::new(1, Vec::new(), Some(ScreenStreamTerminal::producer_failure(failure)));
    let opens = Arc::new(AtomicUsize::new(0));
    let counted = opens.clone();
    let stream = FollowingWatchStream::make(
        first.stream,
        Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { Err(TrailError::new(TrailErrorCode::Cancelled, "Cancelled.")) })
        }),
    );

    let terminal = stream.next().await.unwrap_err();
    assert_eq!(terminal.error.code, TrailErrorCode::ProtocolMismatch);
    assert_eq!(opens.load(Ordering::SeqCst), 0);
    stream.close().await;
    assert!(first.closed.load(Ordering::SeqCst));
}

#[tokio::test]
async fn closing_while_the_next_stretch_opens_cancels_the_open_and_ends_the_stream() {
    let first = FakeStretch::new(1, Vec::new(), None);
    let (started, mut opening) = tokio::sync::mpsc::unbounded_channel();
    let stream = Arc::new(FollowingWatchStream::make(
        first.stream,
        Arc::new(move || {
            started.send(()).unwrap();
            Box::pin(std::future::pending())
        }),
    ));

    let reader = stream.clone();
    let ended = tokio::spawn(async move { reader.next().await });
    opening.recv().await.unwrap();
    stream.close().await;

    assert_eq!(ended.await.unwrap().unwrap(), None);
    assert!(first.closed.load(Ordering::SeqCst));
}
