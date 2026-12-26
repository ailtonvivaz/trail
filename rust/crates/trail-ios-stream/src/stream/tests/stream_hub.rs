use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{RuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenGeometry, ScreenOrientation, ScreenStreamEpoch,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamEvent, ScreenStreamLimits,
    ScreenStreamProducerMetricsRecorder, ScreenStreamStatistics, ScreenStreamTerminalDisposition,
};

use crate::stream::*;
use crate::test_support::{frame_of, geometry, pixel_size, surface};

use ScreenStreamChunkKind::{Configuration, Delta, Keyframe};

type Video = Arc<dyn PlatformScreenStreamSubscription>;

#[derive(Default)]
struct SourceState {
    on_frame: Option<FramebufferHandler>,
    on_terminal: Option<FramebufferTerminalHandler>,
    start_count: usize,
    stop_count: usize,
    current_frame_requests: usize,
    selected: Option<trail_runtime::ScreenPixelSize>,
    on_unselected: Option<FramebufferHandler>,
}

#[derive(Default)]
struct Source(Mutex<SourceState>);

impl Source {
    fn starts(&self) -> usize {
        self.0.lock().unwrap().start_count
    }

    fn stops(&self) -> usize {
        self.0.lock().unwrap().stop_count
    }

    fn requests(&self) -> usize {
        self.0.lock().unwrap().current_frame_requests
    }
}

impl IosSimulatorFramebufferSourcing for Source {
    fn start(&self, on_frame: FramebufferHandler, on_terminal: FramebufferTerminalHandler) -> TrailResult<()> {
        let mut state = self.0.lock().unwrap();
        state.on_frame = Some(on_frame);
        state.on_terminal = Some(on_terminal);
        state.start_count += 1;
        Ok(())
    }

    fn select(&self, native: Option<trail_runtime::ScreenPixelSize>, _: Option<FramebufferCallback>) {
        self.0.lock().unwrap().selected = native;
    }

    fn observe_unselected_frames(&self, handler: Option<FramebufferHandler>) {
        self.0.lock().unwrap().on_unselected = handler;
    }

    fn request_current_frame(&self) {
        self.0.lock().unwrap().current_frame_requests += 1;
    }

    fn stop(&self) {
        let mut state = self.0.lock().unwrap();
        if state.on_frame.is_none() && state.on_terminal.is_none() {
            return;
        }
        state.on_frame = None;
        state.on_terminal = None;
        state.stop_count += 1;
    }
}

#[derive(Clone)]
struct Request {
    frame: IosSimulatorFramebuffer,
    geometry: ScreenGeometry,
    epoch: ScreenStreamEpoch,
    sequence: u64,
    force: bool,
}

struct Encoder {
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    requests: Mutex<Vec<(Request, IosSimulatorH264Completion)>>,
    invalidations: AtomicUsize,
}

impl Encoder {
    fn seeds(&self) -> Vec<u32> {
        self.requests.lock().unwrap().iter().map(|(request, _)| request.frame.seed).collect()
    }

    fn first(&self) -> Request {
        self.requests.lock().unwrap().first().expect("a pending request").0.clone()
    }

    fn pending(&self) -> usize {
        self.requests.lock().unwrap().len()
    }

    fn invalidations(&self) -> usize {
        self.invalidations.load(Ordering::SeqCst)
    }
}

struct EncoderHandle(Arc<Encoder>);

impl IosSimulatorH264Encoding for EncoderHandle {
    fn encode(
        &self,
        frame: &IosSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        force: bool,
        completion: IosSimulatorH264Completion,
    ) {
        let request = Request { frame: frame.clone(), geometry, epoch, sequence, force };
        self.0.requests.lock().unwrap().push((request, completion));
    }

    fn invalidate(&self) {
        self.0.invalidations.fetch_add(1, Ordering::SeqCst);
    }
}

#[derive(Default)]
struct Factory(Mutex<Vec<Arc<Encoder>>>);

impl IosSimulatorH264EncoderFactory for Factory {
    fn make_encoder(
        &self,
        _: &CallbackQueue,
        _: usize,
        _: usize,
        _: i64,
        metrics: Arc<ScreenStreamProducerMetricsRecorder>,
        _: SharedClock,
    ) -> TrailResult<Arc<dyn IosSimulatorH264Encoding>> {
        let encoder = Arc::new(Encoder { metrics, requests: Mutex::default(), invalidations: AtomicUsize::new(0) });
        self.0.lock().unwrap().push(encoder.clone());
        Ok(Arc::new(EncoderHandle(encoder)))
    }
}

struct Fixture {
    queue: CallbackQueue,
    source: Arc<Source>,
    factory: Arc<Factory>,
    clock: Arc<FakeRuntimeClock>,
    hub: IosSimulatorStreamHub,
    portrait: ScreenGeometry,
}

fn portrait_geometry() -> ScreenGeometry {
    geometry(100.0, 200.0, 2.0, DevicePhysicalOrientation::Portrait)
}

impl Fixture {
    fn new() -> Self {
        Self::with(media_queue("stream-hub-test"), 1_000)
    }

    fn with(queue: CallbackQueue, now: u64) -> Self {
        let source = Arc::new(Source::default());
        let factory = Arc::new(Factory::default());
        let clock = Arc::new(FakeRuntimeClock::new(now));
        let hub = IosSimulatorStreamHub::with_parts(IosSimulatorStreamHubParts {
            media_queue: queue.clone(),
            source: source.clone(),
            encoder_factory: factory.clone(),
            metrics: Arc::new(ScreenStreamProducerMetricsRecorder::new()),
            clock: clock.clone(),
            runtime: tokio::runtime::Handle::current(),
            sound: None,
        });
        Self { queue, source, factory, clock, hub, portrait: portrait_geometry() }
    }

    fn open(&self) -> Video {
        let video = self.hub.open_screen_stream(self.portrait).unwrap();
        self.drain();
        video
    }

    fn frame(&self, width: usize, height: usize, seed: u32) -> IosSimulatorFramebuffer {
        frame_of("main", surface(width, height, [0, 0, 0, 255]), seed, self.clock.now())
    }

    fn emit(&self, width: usize, height: usize, seed: u32) {
        let frame = self.frame(width, height, seed);
        let handler = self.source.0.lock().unwrap().on_frame.clone();
        self.queue.exec_sync(move || {
            if let Some(handler) = handler {
                handler(frame);
            }
        });
    }

    fn emit_unselected(&self, width: usize, height: usize, seed: u32) {
        let frame = self.frame(width, height, seed);
        let handler = self.source.0.lock().unwrap().on_unselected.clone();
        self.queue.exec_sync(move || {
            if let Some(handler) = handler {
                handler(frame);
            }
        });
    }

    fn encoder(&self) -> Arc<Encoder> {
        self.factory.0.lock().unwrap().first().expect("an encoder").clone()
    }

    fn last_encoder(&self) -> Arc<Encoder> {
        self.factory.0.lock().unwrap().last().expect("an encoder").clone()
    }

    fn encoder_count(&self) -> usize {
        self.factory.0.lock().unwrap().len()
    }

    fn complete(&self, encoder: &Encoder, decoder_configuration: Option<&[u8]>, is_keyframe: bool) {
        let (request, completion) = encoder.requests.lock().unwrap().remove(0);
        let payload = Bytes::from_static(&[9, 8, 7]);
        let stable = request.frame.width.saturating_mul(request.frame.height).saturating_mul(4);
        encoder.metrics.record_stable_pixel_copy(request.epoch, stable);
        encoder.metrics.record_encoded_payload_materialization(request.epoch.raw_value(), payload.len());
        let encoded = IosSimulatorH264EncodedFrame {
            epoch: request.epoch,
            sequence: request.sequence,
            captured_at_monotonic_nanoseconds: request.frame.captured_at_monotonic_nanoseconds,
            geometry: request.geometry,
            is_keyframe,
            decoder_configuration: decoder_configuration.map(Bytes::copy_from_slice),
            payload,
        };
        self.queue.exec_sync(move || completion(Ok(IosSimulatorH264EncodingOutcome::Encoded(Box::new(encoded)))));
    }

    fn complete_unchanged(&self, encoder: &Encoder) {
        let (_, completion) = encoder.requests.lock().unwrap().remove(0);
        self.queue.exec_sync(move || completion(Ok(IosSimulatorH264EncodingOutcome::Unchanged)));
    }

    fn drain(&self) {
        self.queue.exec_sync(|| {});
    }

    fn buffered(&self) -> Option<u64> {
        self.hub.metrics_diagnostics().subscribers.first().map(|s| s.statistics.buffered_chunk_count)
    }

    async fn publish_delta(&self, seed: u32, encoder: &Encoder, video: &Video) {
        self.emit(200, 400, seed);
        self.complete(encoder, None, false);
        assert_eq!(chunk(video).await.kind, Delta);
    }
}

async fn event(video: &Video) -> ScreenStreamEvent {
    tokio::time::timeout(Duration::from_secs(30), video.next())
        .await
        .expect("an event in time")
        .expect("no terminal")
        .expect("an open stream")
}

async fn chunk(video: &Video) -> EncodedScreenChunk {
    match event(video).await {
        ScreenStreamEvent::Chunk(chunk) => chunk,
        other => panic!("expected an encoded screen chunk, got {other:?}"),
    }
}

async fn companion(video: &Video) -> EncodedScreenChunk {
    match event(video).await {
        ScreenStreamEvent::Companion(chunk) => chunk,
        other => panic!("expected a companion chunk, got {other:?}"),
    }
}

async fn statistics(video: &Video) -> ScreenStreamStatistics {
    match event(video).await {
        ScreenStreamEvent::Statistics(statistics) => *statistics,
        other => panic!("expected screen stream statistics, got {other:?}"),
    }
}

async fn kind(video: &Video) -> ScreenStreamChunkKind {
    chunk(video).await.kind
}

#[tokio::test(flavor = "multi_thread")]
async fn the_source_follows_owners_and_the_encoder_follows_video_subscribers() {
    let fixture = Fixture::new();
    let visual = fixture.hub.open_visual_observation(fixture.portrait).unwrap();
    assert_eq!(fixture.source.starts(), 1);
    assert_eq!(fixture.source.requests(), 1);
    assert_eq!(fixture.encoder_count(), 0);
    assert_eq!(fixture.hub.metrics_diagnostics().producer.active_source_count, 1);

    fixture.emit(200, 400, 1);
    assert_eq!(visual.latest().await.unwrap().sequence, 1);
    assert_eq!(fixture.encoder_count(), 0);

    let video = fixture.open();
    fixture.emit(200, 400, 2);
    let encoder = fixture.encoder();
    assert_eq!(encoder.pending(), 1);
    assert!(encoder.first().force);

    video.cancel();
    fixture.drain();
    assert_eq!(encoder.invalidations(), 1);
    assert_eq!(fixture.source.stops(), 0);

    visual.cancel();
    fixture.drain();
    assert_eq!(fixture.source.stops(), 1);
    assert_eq!(fixture.hub.metrics_diagnostics().producer.active_source_count, 0);
    fixture.hub.shutdown();
    assert_eq!(fixture.source.stops(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_abandoned_visual_latest_removes_its_waiter() {
    let fixture = Fixture::new();
    let visual: Arc<dyn trail_runtime::PlatformVisualObservationSubscription> =
        Arc::from(fixture.hub.open_visual_observation(fixture.portrait).unwrap());
    let waiting = visual.clone();
    let latest = tokio::spawn(async move { waiting.latest().await });
    tokio::time::timeout(Duration::from_secs(30), async {
        while fixture.hub.pending_visual_wait_count() != 1 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("a pending wait");

    latest.abort();
    assert!(latest.await.unwrap_err().is_cancelled());
    assert_eq!(fixture.hub.pending_visual_wait_count(), 0);

    visual.cancel();
    fixture.drain();
    assert_eq!(fixture.source.stops(), 1);
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn one_encode_in_flight_keeps_only_the_newest_pending_frame() {
    let fixture = Fixture::new();
    let video = fixture.open();
    fixture.emit(200, 400, 1);
    fixture.emit(200, 400, 2);
    fixture.emit(200, 400, 3);

    let encoder = fixture.encoder();
    assert_eq!(encoder.seeds(), [1]);

    fixture.complete(&encoder, Some(&[1, 2, 3]), true);
    assert_eq!(encoder.seeds(), [3]);
    assert_eq!(kind(&video).await, Configuration);
    assert_eq!(kind(&video).await, Keyframe);
    let statistics = statistics(&video).await;
    let producer = statistics.producer;
    assert_eq!(producer.captured_frame_count, 3);
    assert_eq!(producer.encoded_frame_count, 1);
    assert_eq!(producer.coalesced_frame_count, 2);
    assert_eq!(producer.producer_dropped_frame_count, 1);
    assert_eq!(producer.keyframe_count, 1);
    assert_eq!(producer.encoded_byte_count, 3);
    assert_eq!(producer.active_source_count, 1);
    assert_eq!(producer.active_encoder_count, 1);
    assert_eq!(producer.active_subscriber_count, 1);
    assert_eq!(producer.encode_in_flight_count, 0);
    assert_eq!(producer.pending_frame_count, 0);
    assert_eq!(producer.capture_to_encode_start_nanoseconds.sample_count, 1);
    assert_eq!(statistics.subscriber.buffered_chunk_count, 2);

    video.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unchanged_completion_publishes_nothing_and_admits_the_pending_frame() {
    let fixture = Fixture::new();
    let video = fixture.open();
    fixture.emit(200, 400, 1);
    let encoder = fixture.encoder();
    fixture.complete(&encoder, Some(&[1, 2, 3]), true);
    for _ in 0..3 {
        event(&video).await;
    }
    assert_eq!(fixture.buffered(), Some(0));

    fixture.emit(200, 400, 2);
    fixture.emit(200, 400, 3);
    assert_eq!(encoder.seeds(), [2]);

    fixture.complete_unchanged(&encoder);

    assert_eq!(encoder.seeds(), [3]);
    assert_eq!(fixture.buffered(), Some(0));
    let producer = fixture.hub.metrics_diagnostics().producer;
    assert_eq!(producer.captured_frame_count, 3);
    assert_eq!(producer.encoded_frame_count, 1);
    assert_eq!(producer.stable_pixel_copy_count, 1);
    assert_eq!(producer.encode_in_flight_count, 1);
    assert_eq!(producer.pending_frame_count, 0);

    fixture.complete(&encoder, None, false);
    assert_eq!(kind(&video).await, Delta);
    let producer = fixture.hub.metrics_diagnostics().producer;
    assert_eq!(producer.encoded_frame_count, 2);
    assert_eq!(producer.stable_pixel_copy_count, 2);
    assert_eq!(producer.encode_in_flight_count, 0);
    assert_eq!(producer.pending_frame_count, 0);

    video.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn late_subscribers_and_resizes_get_configuration_and_a_fresh_idr() {
    let fixture = Fixture::new();
    let first = fixture.open();
    fixture.emit(200, 400, 1);
    let portrait_encoder = fixture.encoder();
    fixture.complete(&portrait_encoder, Some(&[1, 2, 3]), true);
    assert_eq!(kind(&first).await, Configuration);
    assert_eq!(kind(&first).await, Keyframe);

    let late = fixture.open();
    fixture.emit(200, 400, 2);
    assert!(portrait_encoder.first().force);
    fixture.complete(&portrait_encoder, None, true);
    assert_eq!(kind(&late).await, Configuration);
    assert_eq!(kind(&late).await, Keyframe);

    let requests_before_resize = fixture.source.requests();
    fixture.emit(400, 200, 3);
    fixture.drain();
    assert_eq!(fixture.source.requests(), requests_before_resize);
    let landscape_encoder = fixture.last_encoder();
    assert!(!Arc::ptr_eq(&landscape_encoder, &portrait_encoder));
    assert_eq!(landscape_encoder.first().epoch.raw_value(), 2);
    assert!(landscape_encoder.first().force);
    fixture.complete(&landscape_encoder, Some(&[4, 5, 6]), true);

    for video in [&first, &late] {
        let configuration = chunk(video).await;
        let keyframe = chunk(video).await;
        assert_eq!((configuration.kind, configuration.epoch.raw_value()), (Configuration, 2));
        assert_eq!((keyframe.kind, keyframe.epoch.raw_value()), (Keyframe, 2));
    }

    first.cancel();
    late.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_requested_synchronization_emits_one_confirmation_idr() {
    let fixture = Fixture::new();
    let video = fixture.open();
    let initial_requests = fixture.source.requests();

    fixture.emit(200, 400, 1);
    let encoder = fixture.encoder();
    assert!(encoder.first().force);
    fixture.complete(&encoder, Some(&[1, 2, 3]), true);
    assert_eq!(fixture.source.requests(), initial_requests + 1);

    fixture.emit(200, 400, 2);
    assert!(encoder.first().force);
    fixture.complete(&encoder, None, true);
    assert_eq!(fixture.source.requests(), initial_requests + 1);

    video.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn any_geometry_change_starts_a_new_epoch() {
    let fixture = Fixture::new();
    let first = fixture.open();
    fixture.emit(200, 400, 1);
    let first_encoder = fixture.encoder();
    fixture.complete(&first_encoder, Some(&[1, 2, 3]), true);
    for _ in 0..3 {
        event(&first).await;
    }

    let upside_down = geometry(100.0, 200.0, 2.0, DevicePhysicalOrientation::PortraitUpsideDown);
    let late = fixture.hub.open_screen_stream(upside_down).unwrap();
    fixture.drain();
    fixture.emit(200, 400, 2);

    let second_encoder = fixture.last_encoder();
    assert!(!Arc::ptr_eq(&second_encoder, &first_encoder));
    assert_eq!(first_encoder.invalidations(), 1);
    let request = second_encoder.first();
    assert_eq!(request.epoch.raw_value(), 2);
    assert_eq!(request.geometry, upside_down);
    assert!(request.force);
    fixture.complete(&second_encoder, Some(&[4, 5, 6]), true);

    for video in [&first, &late] {
        let configuration = chunk(video).await;
        let keyframe = chunk(video).await;
        assert_eq!((configuration.kind, configuration.epoch.raw_value()), (Configuration, 2));
        assert_eq!((keyframe.kind, keyframe.epoch.raw_value()), (Keyframe, 2));
    }

    first.cancel();
    late.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_other_panels_frames_reach_subscribers_as_a_companion_sequence() {
    let fixture = Fixture::new();
    let folded = ScreenGeometry::new(
        fixture.portrait.viewport_in_screen_points,
        fixture.portrait.pixel_size,
        fixture.portrait.scale,
        Some(DevicePhysicalOrientation::Portrait),
        Some(ScreenDisplay::new(1, 2, Some(DevicePosture::Folded), pixel_size(200, 400), 0).unwrap()),
        None,
    )
    .unwrap();
    let video = fixture.hub.open_screen_stream(folded).unwrap();
    fixture.drain();
    assert_eq!(fixture.source.0.lock().unwrap().selected, Some(pixel_size(200, 400)));
    assert!(fixture.source.0.lock().unwrap().on_unselected.is_some());

    fixture.emit_unselected(600, 300, 1);
    let encoder = fixture.encoder();
    assert!(encoder.first().force);
    assert_eq!(encoder.first().geometry.pixel_size, Some(pixel_size(600, 300)));
    fixture.complete(&encoder, Some(&[1]), true);

    let configuration = companion(&video).await;
    let keyframe = companion(&video).await;
    assert_eq!(configuration.kind, Configuration);
    assert_eq!(keyframe.kind, Keyframe);
    assert_eq!(keyframe.sequence, configuration.sequence + 1);

    fixture.emit_unselected(600, 300, 2);
    fixture.complete(&encoder, None, false);
    let delta = companion(&video).await;
    assert_eq!((delta.kind, delta.epoch), (Delta, keyframe.epoch));

    video.cancel();
    fixture.drain();
    assert_eq!(encoder.invalidations(), 1);
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_typed_source_terminal_resumes_pending_video_and_visual_consumers() {
    let fixture = Fixture::new();
    let video = fixture.hub.open_screen_stream(fixture.portrait).unwrap();
    let visual = fixture.hub.open_visual_observation(fixture.portrait).unwrap();
    let failure = TrailError::new(TrailErrorCode::DeviceChanged, "Framebuffer generation changed.");

    let (video_event, visual_sample, ()) = tokio::join!(video.next(), visual.latest(), async {
        let handler = fixture.source.0.lock().unwrap().on_terminal.clone().expect("a terminal handler");
        fixture.queue.exec_sync(move || handler(failure));
    });

    let terminal = video_event.expect_err("a failed video subscription");
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(visual_sample.expect_err("a failed sample").code, TrailErrorCode::DeviceChanged);

    fixture.hub.shutdown();
    fixture.hub.shutdown();
    assert_eq!(fixture.source.stops(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_slow_subscriber_recovers_at_a_fresh_idr_while_two_keep_up() {
    let fixture = Fixture::new();
    let fast = [fixture.open(), fixture.open()];
    let slow = fixture.open();
    fixture.emit(200, 400, 1);
    let encoder = fixture.encoder();
    fixture.complete(&encoder, Some(&[1, 2, 3]), true);
    let single = fixture.hub.metrics_diagnostics().producer;
    assert_eq!(single.stable_pixel_copy_count, 1);
    assert_eq!(single.encoded_payload_materialization_count, 1);
    for video in &fast {
        chunk(video).await;
        chunk(video).await;
        statistics(video).await;
    }

    let requests_before_pressure = fixture.source.requests();
    let mut last_consumed = 0;
    let mut resynchronization_requested = false;
    for seed in 2..=12 {
        fixture.emit(200, 400, seed);
        fixture.complete(&encoder, None, false);
        fixture.drain();
        if fixture.source.requests() > requests_before_pressure {
            resynchronization_requested = true;
            break;
        }
        last_consumed = chunk(&fast[0]).await.sequence;
        assert_eq!(chunk(&fast[1]).await.sequence, last_consumed);
    }
    assert!(resynchronization_requested);

    fixture.emit(200, 400, 13);
    assert!(encoder.first().force);
    fixture.complete(&encoder, None, true);

    let mut preserved_delta = None;
    let mut shared_configuration = None;
    for video in &fast {
        let delta = chunk(video).await;
        let configuration = chunk(video).await;
        let keyframe = chunk(video).await;
        assert_eq!((delta.kind, configuration.kind, keyframe.kind), (Delta, Configuration, Keyframe));
        assert!(delta.sequence > last_consumed);
        assert_eq!(*preserved_delta.get_or_insert(delta.sequence), delta.sequence);
        assert!(configuration.sequence > delta.sequence);
        assert_eq!(*shared_configuration.get_or_insert(configuration.sequence), configuration.sequence);
        assert_eq!(keyframe.sequence, configuration.sequence + 1);
    }
    let configuration = chunk(&slow).await;
    let keyframe = chunk(&slow).await;
    assert_eq!((configuration.kind, keyframe.kind), (Configuration, Keyframe));
    assert!(configuration.sequence < keyframe.sequence);
    assert!(Some(configuration.sequence) > preserved_delta);
    assert_eq!(Some(configuration.sequence), shared_configuration);

    for video in fast.iter().chain([&slow]) {
        video.cancel();
    }
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn statistics_need_thirty_frames_and_half_a_second() {
    let fixture = Fixture::new();
    let video = fixture.open();
    fixture.emit(200, 400, 1);
    let encoder = fixture.encoder();
    fixture.complete(&encoder, Some(&[1, 2, 3]), true);
    chunk(&video).await;
    chunk(&video).await;
    assert_eq!(statistics(&video).await.producer.encoded_frame_count, 1);

    fixture.clock.advance_by(500_000_000);
    for seed in 2..=30 {
        fixture.publish_delta(seed, &encoder, &video).await;
        assert_eq!(fixture.buffered(), Some(0));
    }
    fixture.publish_delta(31, &encoder, &video).await;
    let frame_bounded = statistics(&video).await;
    assert_eq!(frame_bounded.producer.encoded_frame_count, 31);

    for seed in 32..=61 {
        fixture.publish_delta(seed, &encoder, &video).await;
        assert_eq!(fixture.buffered(), Some(0));
    }
    fixture.clock.advance_by(500_000_000);
    fixture.publish_delta(62, &encoder, &video).await;
    let time_bounded = statistics(&video).await;
    assert_eq!(time_bounded.producer.encoded_frame_count, 62);
    assert_eq!(
        time_bounded.sampled_at_monotonic_nanoseconds - frame_bounded.sampled_at_monotonic_nanoseconds,
        500_000_000
    );

    video.cancel();
    fixture.drain();
    fixture.hub.shutdown();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_thousand_open_frame_close_cycles_leave_every_gauge_at_zero() {
    let queue = media_queue("stream-hub-stress-test");
    for cycle in 0..1_000u32 {
        let fixture = Fixture::with(queue.clone(), u64::from(cycle + 1) * 1_000);
        let video = fixture.open();
        fixture.emit(1, 1, cycle + 1);
        let encoder = fixture.encoder();
        fixture.complete(&encoder, Some(&[1]), true);

        let live = fixture.hub.metrics_diagnostics();
        let producer = live.producer;
        assert_eq!(producer.captured_frame_count, 1);
        assert_eq!(producer.encoded_frame_count, 1);
        assert_eq!(producer.encoded_payload_materialization_count, 1);
        assert_eq!(producer.stable_pixel_copy_count, 1);
        assert_eq!(producer.active_source_count, 1);
        assert_eq!(producer.active_encoder_count, 1);
        assert_eq!(producer.active_subscriber_count, 1);
        assert_eq!(producer.encode_in_flight_count, 0);
        assert_eq!(producer.pending_frame_count, 0);
        let subscriber = live.subscribers.first().expect("a subscriber");
        assert!(subscriber.maximum_buffered_chunk_count <= ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS as u64);
        assert!(subscriber.maximum_buffered_byte_count <= ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES as u64);
        assert_eq!(fixture.hub.statistics_snapshots().len(), 1);

        video.cancel();
        fixture.drain();
        fixture.hub.shutdown();
        let closed = fixture.hub.metrics_diagnostics().producer;
        assert_eq!(closed.active_source_count, 0);
        assert_eq!(closed.active_encoder_count, 0);
        assert_eq!(closed.active_subscriber_count, 0);
        assert_eq!(closed.registered_framebuffer_callback_count, 0);
        assert_eq!(closed.encode_in_flight_count, 0);
        assert_eq!(closed.pending_frame_count, 0);
        assert_eq!(closed.encoded_payload_materialization_count, 1);
        assert_eq!(closed.stable_pixel_copy_count, 1);
        assert_eq!(fixture.source.stops(), 1);
        assert_eq!(encoder.invalidations(), 1);
    }
}

#[test]
fn published_geometry_is_upright_and_keeps_the_declared_display() {
    let display = ScreenDisplay::new(3, 2, Some(DevicePosture::Unfolded), pixel_size(2006, 2852), 1).unwrap();
    let declared = ScreenGeometry::new(
        trail_runtime::ScreenRect::new(0.0, 0.0, 2852.0 / 3.0, 2006.0 / 3.0).unwrap(),
        Some(pixel_size(2852, 2006)),
        3.0,
        None,
        Some(display),
        None,
    )
    .unwrap();
    let upright =
        IosSimulatorStreamHub::geometry(&frame_of("inner", surface(2853, 2007, [0; 4]), 1, 1), &declared).unwrap();
    assert_eq!(upright.pixel_size, Some(pixel_size(2853, 2007)));
    assert_eq!(upright.orientation, ScreenOrientation::Landscape);
    assert_eq!(upright.display, Some(display));
    let native =
        IosSimulatorStreamHub::geometry(&frame_of("inner", surface(2006, 2852, [0; 4]), 2, 2), &declared).unwrap();
    assert_eq!(native.pixel_size, Some(pixel_size(2852, 2006)));
    assert_eq!(native.orientation, ScreenOrientation::Landscape);
}
