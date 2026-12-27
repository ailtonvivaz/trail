//! One warm producer fanned out to its stream and visual subscribers.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::FutureExt as _;
use trail_android_stream::{
    AndroidScreenStreamEventHandler, AndroidScreenStreamHub, AndroidScreenStreamHubbing, AndroidScreenStreamPacket,
    AndroidScreenStreamSourceEvent, AndroidScreenStreamSourcing, AndroidScreenStreamTerminalHandler,
    AndroidScreenStreamVisualFrame,
};
use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    CleanupFailure, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionTeardownReport, visual_observation_limits,
};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamEvent, ScreenStreamFormat, ScreenStreamTerminal,
    ScreenStreamTerminalDisposition,
};

fn geometry(width: i64, height: i64, scale: f64) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64, height as f64).unwrap(),
        Some(ScreenPixelSize::new((width as f64 * scale) as i64, (height as f64 * scale) as i64).unwrap()),
        scale,
        None,
        None,
        None,
    )
    .unwrap()
}

#[derive(Default)]
struct SourceState {
    on_event: Option<AndroidScreenStreamEventHandler>,
    on_terminal: Option<AndroidScreenStreamTerminalHandler>,
    starts: usize,
    stops: usize,
    keyframe_requests: usize,
    visual_requests: usize,
    timestamp: u64,
    declared_geometry: Option<ScreenGeometry>,
    stop_report: Option<SessionTeardownReport>,
    recoveries: usize,
}

#[derive(Default)]
struct FakeSource(Mutex<SourceState>);

impl FakeSource {
    fn emission(&self) -> (AndroidScreenStreamEventHandler, u64) {
        let mut state = self.0.lock().unwrap();
        state.timestamp += 1;
        (state.on_event.clone().unwrap(), state.timestamp)
    }

    fn emit_packet(&self, kind: ScreenStreamChunkKind, geometry: ScreenGeometry, byte: u8) {
        let (on_event, timestamp) = self.emission();
        on_event(AndroidScreenStreamSourceEvent::Packet(AndroidScreenStreamPacket {
            kind,
            format: ScreenStreamFormat::AnnexB,
            captured_at_monotonic_nanoseconds: timestamp,
            geometry,
            payload: Bytes::from(vec![byte]),
        }));
    }

    fn emit_visual(&self, geometry: ScreenGeometry, value: u8) {
        let (on_event, timestamp) = self.emission();
        on_event(AndroidScreenStreamSourceEvent::Visual(AndroidScreenStreamVisualFrame {
            captured_at_monotonic_nanoseconds: timestamp,
            geometry,
            luma: vec![value; visual_observation_limits::SAMPLE_BYTE_COUNT],
        }));
    }

    fn fail(&self, error: TrailError) {
        let on_terminal = self.0.lock().unwrap().on_terminal.clone().unwrap();
        on_terminal(error);
    }
}

#[async_trait]
impl AndroidScreenStreamSourcing for FakeSource {
    fn start(
        &self,
        declared_geometry: ScreenGeometry,
        on_event: AndroidScreenStreamEventHandler,
        on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()> {
        let mut state = self.0.lock().unwrap();
        state.starts += 1;
        state.declared_geometry = Some(declared_geometry);
        state.on_event = Some(on_event);
        state.on_terminal = Some(on_terminal);
        Ok(())
    }

    fn request_keyframe(&self) {
        self.0.lock().unwrap().keyframe_requests += 1;
    }

    fn request_visual_sample(&self) {
        self.0.lock().unwrap().visual_requests += 1;
    }

    async fn stop(&self) -> SessionTeardownReport {
        let mut state = self.0.lock().unwrap();
        state.stops += 1;
        state.on_event = None;
        state.on_terminal = None;
        state.stop_report.clone().unwrap_or_else(SessionTeardownReport::clean)
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> SessionTeardownReport {
        self.0.lock().unwrap().recoveries += 1;
        SessionTeardownReport::clean()
    }
}

fn hub() -> (Arc<FakeSource>, Arc<AndroidScreenStreamHub>) {
    let source = Arc::new(FakeSource::default());
    let hub = AndroidScreenStreamHub::new(source.clone(), ContinuousRuntimeClock::shared());
    (source, hub)
}

fn encoded(delivery: Result<Option<ScreenStreamEvent>, ScreenStreamTerminal>) -> EncodedScreenChunk {
    match delivery.unwrap() {
        Some(ScreenStreamEvent::Chunk(chunk)) => chunk,
        other => panic!("expected an encoded chunk, got {other:?}"),
    }
}

#[tokio::test]
async fn one_warm_source_fans_out_and_geometry_creates_a_new_decoder_epoch() {
    let (source, hub) = hub();
    let portrait = geometry(100, 200, 2.0);
    let landscape = geometry(200, 100, 2.0);
    let first = hub.open_screen_stream(portrait).unwrap();
    let second = hub.open_screen_stream(portrait).unwrap();

    {
        let state = source.0.lock().unwrap();
        assert_eq!(state.starts, 1);
        assert_eq!(state.declared_geometry, Some(portrait));
        assert_eq!(state.keyframe_requests, 1);
    }
    source.emit_packet(ScreenStreamChunkKind::Configuration, portrait, 1);
    source.emit_packet(ScreenStreamChunkKind::Keyframe, portrait, 2);

    let first_configuration = encoded(first.next().await);
    let first_keyframe = encoded(first.next().await);
    let second_configuration = encoded(second.next().await);
    let second_keyframe = encoded(second.next().await);
    assert_eq!(first_configuration.sequence, 1);
    assert_eq!(first_keyframe.sequence, 2);
    assert_eq!(first_configuration.captured_at_monotonic_nanoseconds, 2);
    assert_eq!(first_keyframe.captured_at_monotonic_nanoseconds, 2);
    assert_eq!(first_configuration.geometry, first_keyframe.geometry);
    assert_eq!(first_configuration.payload, Bytes::from(vec![1]));
    assert_eq!(second_configuration, first_configuration);
    assert_eq!(second_keyframe, first_keyframe);
    for chunk in [&first_configuration, &first_keyframe, &second_configuration, &second_keyframe] {
        assert_eq!(chunk.epoch.raw_value(), 1);
    }

    source.emit_packet(ScreenStreamChunkKind::Configuration, landscape, 3);
    source.emit_packet(ScreenStreamChunkKind::Keyframe, landscape, 4);
    assert_eq!(source.0.lock().unwrap().keyframe_requests, 1);
    let next_configuration = encoded(first.next().await);
    let next_keyframe = encoded(first.next().await);
    assert_eq!(next_configuration.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(next_keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(next_configuration.sequence, 3);
    assert_eq!(next_keyframe.sequence, 4);
    assert_eq!(next_configuration.captured_at_monotonic_nanoseconds, next_keyframe.captured_at_monotonic_nanoseconds);
    assert_eq!(next_configuration.epoch.raw_value(), 2);
    assert_eq!(next_keyframe.epoch.raw_value(), 2);

    first.cancel();
    second.cancel();
    let (report, repeated) = tokio::join!(hub.shutdown(), hub.shutdown());
    assert!(report.resource_absence_proven);
    assert_eq!(repeated, report);
    assert_eq!(source.0.lock().unwrap().stops, 1);
}

#[tokio::test]
async fn an_explicit_idr_after_prior_media_publishes_a_fresh_monotonic_pair() {
    let (source, hub) = hub();
    let geometry = geometry(100, 200, 1.0);
    let stream = hub.open_screen_stream(geometry).unwrap();

    source.emit_packet(ScreenStreamChunkKind::Configuration, geometry, 1);
    source.emit_packet(ScreenStreamChunkKind::Keyframe, geometry, 2);
    let initial_configuration = encoded(stream.next().await);
    let initial_keyframe = encoded(stream.next().await);
    assert_eq!(initial_configuration.sequence, 1);
    assert_eq!(initial_keyframe.sequence, 2);

    source.emit_packet(ScreenStreamChunkKind::Delta, geometry, 3);
    let delta = encoded(stream.next().await);
    assert_eq!(delta.kind, ScreenStreamChunkKind::Delta);
    assert_eq!(delta.sequence, 3);

    stream.request_keyframe();
    assert_eq!(source.0.lock().unwrap().keyframe_requests, 2);
    source.emit_packet(ScreenStreamChunkKind::Keyframe, geometry, 4);
    let next_configuration = encoded(stream.next().await);
    let next_keyframe = encoded(stream.next().await);
    assert_eq!(next_configuration.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(next_configuration.sequence, 4);
    assert_eq!(next_keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(next_keyframe.sequence, 5);
    assert!(next_configuration.sequence > delta.sequence);
    assert_eq!(next_configuration.sequence + 1, next_keyframe.sequence);
    assert_eq!(next_configuration.captured_at_monotonic_nanoseconds, next_keyframe.captured_at_monotonic_nanoseconds);
    assert_eq!(next_configuration.payload, initial_configuration.payload);

    stream.cancel();
    assert!(hub.shutdown().await.resource_absence_proven);
}

#[tokio::test]
async fn an_idr_without_decoder_configuration_terminates_the_producer_generation() {
    let (source, hub) = hub();
    let geometry = geometry(100, 200, 1.0);
    let stream = hub.open_screen_stream(geometry).unwrap();

    source.emit_packet(ScreenStreamChunkKind::Keyframe, geometry, 7);
    let terminal = stream.next().await.unwrap_err();

    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(hub.shutdown().await.resource_absence_proven);
}

#[tokio::test]
async fn visual_observations_return_a_fresh_bounded_sample() {
    let (source, hub) = hub();
    let portrait = geometry(100, 200, 1.0);
    let observation = hub.open_visual_observation(portrait).unwrap();

    source.emit_visual(portrait, 7);
    let first = observation.latest().await.unwrap();
    assert_eq!(first.epoch.raw_value(), 1);
    assert_eq!(first.sequence, 1);
    assert_eq!(first.luma, vec![7; visual_observation_limits::SAMPLE_BYTE_COUNT]);

    source.emit_visual(portrait, 9);
    let second = observation.latest().await.unwrap();
    assert_eq!(second.sequence, 2);
    assert_eq!(second.luma.first(), Some(&9));
    observation.cancel();
    assert!(hub.shutdown().await.resource_absence_proven);
}

#[tokio::test]
async fn no_sample_from_before_an_action_is_left_for_the_read_after_it() {
    let (source, hub) = hub();
    let portrait = geometry(100, 200, 1.0);
    let observation = hub.open_visual_observation(portrait).unwrap();
    let mut answered = 0;
    let mut answer_requests = |luma: u8| {
        let requested = source.0.lock().unwrap().visual_requests;
        for _ in answered..requested {
            source.emit_visual(portrait, luma);
        }
        answered = requested;
    };

    let mut baseline = observation.latest();
    assert!((&mut baseline).now_or_never().is_none());
    answer_requests(5);
    assert_eq!(baseline.await.unwrap().luma.first(), Some(&5));

    let mut after_the_action = observation.latest();
    assert!((&mut after_the_action).now_or_never().is_none());
    answer_requests(9);
    assert_eq!(after_the_action.await.unwrap().luma.first(), Some(&9));
    observation.cancel();
    assert!(hub.shutdown().await.resource_absence_proven);
}

#[tokio::test]
async fn a_dropped_visual_wait_leaves_the_next_one_usable() {
    let (source, hub) = hub();
    let portrait = geometry(100, 200, 1.0);
    let observation = hub.open_visual_observation(portrait).unwrap();

    {
        let mut waiting = observation.latest();
        assert!((&mut waiting).now_or_never().is_none());
        assert_eq!(source.0.lock().unwrap().visual_requests, 1);
    }

    source.emit_visual(portrait, 5);
    let next = observation.latest().await.unwrap();
    assert_eq!(next.luma.first(), Some(&5));
    observation.cancel();
    assert!(hub.shutdown().await.resource_absence_proven);
}

#[tokio::test]
async fn a_producer_failure_is_shared_and_teardown_stays_idempotent() {
    let (source, hub) = hub();
    let stream = hub.open_screen_stream(geometry(100, 200, 1.0)).unwrap();
    source.fail(TrailError::new(TrailErrorCode::HostTransportUnavailable, "the producer exited").retryable(true));

    let terminal = stream.next().await.unwrap_err();
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::HostTransportUnavailable);
    let report = hub.shutdown().await;
    stream.cancel();
    assert!(report.resource_absence_proven);
    assert_eq!(source.0.lock().unwrap().stops, 1);
}

#[tokio::test]
async fn an_inconclusive_shutdown_can_prove_absence_on_a_later_recovery() {
    let (source, hub) = hub();
    source.0.lock().unwrap().stop_report = Some(SessionTeardownReport::new(
        false,
        vec![CleanupFailure::new(
            "android-emulator-frames",
            TrailErrorCode::HostTransportUnavailable,
            "The initial reverse cleanup was inconclusive.",
        )],
    ));
    let stream = hub.open_screen_stream(geometry(100, 200, 2.0)).unwrap();

    let initial = hub.shutdown().await;
    assert!(!initial.resource_absence_proven);
    assert_eq!(source.0.lock().unwrap().stops, 1);

    let recovered = hub.recover_absence(None).await;
    assert!(recovered.resource_absence_proven);
    assert_eq!(source.0.lock().unwrap().recoveries, 1);

    let cached = hub.recover_absence(None).await;
    assert_eq!(cached, recovered);
    assert_eq!(source.0.lock().unwrap().recoveries, 1);
    stream.cancel();
}
