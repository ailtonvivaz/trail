//! `trail stream`: the observed events as text or NDJSON, how a stream ends and how it is closed.

#[macro_use]
mod support;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use tokio::sync::mpsc;
use trail_cli::StreamCadenceTracker;
use trail_cli::environment::{CommandScreenStream, DaemonEnvironment, Events, StreamClose};
use trail_client::installation::Notice;
use trail_client::stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCloseReason, ScreenStreamClosed, ScreenStreamCodec,
    ScreenStreamEpoch, ScreenStreamEvent, ScreenStreamFormat, ScreenStreamGeometry, ScreenStreamOpened,
    ScreenStreamReady, ScreenStreamReconnect, ScreenStreamStatistics,
};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};

const PAYLOAD: &str = "SECRET-BINARY-PAYLOAD";

type Item = TrailClientResult<ScreenStreamEvent>;

/// One scripted stream. The events stay open until a terminal event, a terminal error or `close`.
struct Lifecycle {
    sender: Mutex<Option<mpsc::UnboundedSender<Item>>>,
    receiver: Mutex<Option<mpsc::UnboundedReceiver<Item>>>,
    terminal_event_enqueued: bool,
    close_error: Option<TrailClientError>,
    close_calls: Mutex<usize>,
}

impl Lifecycle {
    fn new(events: Vec<ScreenStreamEvent>) -> Self {
        Self::failing(events, None, None)
    }

    fn failing(
        events: Vec<ScreenStreamEvent>,
        terminal_error: Option<TrailClientError>,
        close_error: Option<TrailClientError>,
    ) -> Self {
        let (sender, receiver) = mpsc::unbounded_channel();
        let terminal_event_enqueued = events.iter().any(|event| matches!(event, ScreenStreamEvent::Closed(_)));
        for event in events {
            sender.send(Ok(event)).unwrap();
        }
        let finished = terminal_error.is_some() || terminal_event_enqueued;
        if let Some(error) = terminal_error {
            sender.send(Err(error)).unwrap();
        }
        Self {
            sender: Mutex::new((!finished).then_some(sender)),
            receiver: Mutex::new(Some(receiver)),
            terminal_event_enqueued,
            close_error,
            close_calls: Mutex::new(0),
        }
    }

    fn close_calls(&self) -> usize {
        *locked(&self.close_calls)
    }
}

struct Closer(Arc<Lifecycle>);

#[async_trait]
impl StreamClose for Closer {
    async fn close(&self) -> TrailClientResult<()> {
        let lifecycle = &self.0;
        *locked(&lifecycle.close_calls) += 1;
        if let Some(sender) = locked(&lifecycle.sender).take()
            && !lifecycle.terminal_event_enqueued
        {
            // A consumer that stopped reading has no one left to tell.
            sender.send(Ok(closed("stream-test", "ios:one", ScreenStreamCloseReason::ClientRequest))).map_err(
                |_| {
                    TrailClientError::new(
                        TrailClientErrorCode::Cancelled,
                        "The fake Client consumer was cancelled before close.",
                    )
                },
            )?;
        }
        lifecycle.close_error.clone().map_or(Ok(()), Err)
    }
}

struct StreamBackend {
    harness: Harness,
    lifecycle: Arc<Lifecycle>,
}

impl StreamBackend {
    /// A backend whose duration never elapses and whose interrupt never arrives.
    fn new(lifecycle: Lifecycle) -> Self {
        let mut harness = Harness::new();
        harness.duration_never_elapses = true;
        Self { harness, lifecycle: Arc::new(lifecycle) }
    }
}

#[async_trait]
impl DaemonEnvironment for StreamBackend {
    async fn open_screen_stream(&self, device_id: &str) -> TrailClientResult<CommandScreenStream> {
        self.harness.record(format!("openScreenStream:{device_id}"));
        let receiver = locked(&self.lifecycle.receiver).take().expect("the stream opens once");
        let events: Events<ScreenStreamEvent> =
            Box::pin(futures_util::stream::unfold(receiver, |mut receiver| async {
                receiver.recv().await.map(|item| (item, receiver))
            }));
        Ok(CommandScreenStream {
            opened: ScreenStreamOpened {
                stream_id: "stream-test".to_owned(),
                device_id: "ios:one".to_owned(),
                session_id: "session-test".to_owned(),
                generation: 4,
                reconnected: false,
            },
            events,
            closer: Box::new(Closer(self.lifecycle.clone())),
        })
    }
}

command_environment!(StreamBackend);
unused_families!(StreamBackend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment,
    ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment,
    UpdateEnvironment);

fn opened(reconnected: bool, device_id: &str) -> ScreenStreamEvent {
    ScreenStreamEvent::Opened(ScreenStreamOpened {
        stream_id: if reconnected { "stream-reconnected" } else { "stream-test" }.to_owned(),
        device_id: device_id.to_owned(),
        session_id: "session-test".to_owned(),
        generation: 4,
        reconnected,
    })
}

fn closed(stream_id: &str, device_id: &str, reason: ScreenStreamCloseReason) -> ScreenStreamEvent {
    ScreenStreamEvent::Closed(ScreenStreamClosed {
        stream_id: stream_id.to_owned(),
        device_id: device_id.to_owned(),
        session_id: "session-test".to_owned(),
        reason,
    })
}

fn terminal_events(device_id: &str) -> Vec<ScreenStreamEvent> {
    vec![opened(false, device_id), closed("stream-test", device_id, ScreenStreamCloseReason::Disconnected)]
}

fn epoch(value: u64) -> ScreenStreamEpoch {
    ScreenStreamEpoch::new(value).unwrap()
}

fn geometry() -> ScreenStreamGeometry {
    ScreenStreamGeometry::new(1_170, 2_532, None).unwrap()
}

fn chunk(kind: ScreenStreamChunkKind, sequence: u64, captured_at: u64, epoch_value: u64) -> ScreenStreamEvent {
    ScreenStreamEvent::Chunk(
        EncodedScreenChunk::new(
            kind,
            ScreenStreamCodec::H264,
            ScreenStreamFormat::Avcc,
            epoch(epoch_value),
            sequence,
            captured_at,
            geometry(),
            PAYLOAD.as_bytes().to_vec(),
        )
        .unwrap(),
    )
}

fn statistics() -> ScreenStreamEvent {
    let histogram = json!({
        "sampleCount": 1,
        "totalNanoseconds": 1_000,
        "maximumNanoseconds": 1_000,
        "cumulativeBucketCounts": vec![1; 15],
    });
    let payload: ScreenStreamStatistics = serde_json::from_value(json!({
        "sampledAtMonotonicNanoseconds": 1_100_000_000_u64,
        "epoch": 7,
        "producer": {
            "capturedFrameCount": 30,
            "coalescedFrameCount": 1,
            "producerDroppedFrameCount": 0,
            "encodedFrameCount": 28,
            "keyframeCount": 3,
            "encodedByteCount": 42_000,
            "stablePixelCopyCount": 28,
            "stablePixelCopiedByteCount": 84_000,
            "encodedPayloadMaterializationCount": 28,
            "encodedPayloadMaterializedByteCount": 42_000,
            "activeSourceCount": 1,
            "activeEncoderCount": 1,
            "activeSubscriberCount": 1,
            "registeredFramebufferCallbackCount": 1,
            "encodeInFlightCount": 0,
            "pendingFrameCount": 0,
            "captureToEncodeStartNanoseconds": histogram,
            "encodeNanoseconds": histogram,
        },
        "subscriber": {
            "droppedFrameCount": 2,
            "resynchronizationCount": 1,
            "bufferedChunkCount": 0,
            "bufferedByteCount": 0,
            "awaitingKeyframeCount": 0,
            "queueNanoseconds": histogram,
            "firstSynchronizationPointNanoseconds": histogram,
        },
        "transport": {
            "writtenMediaCount": 28,
            "writtenMediaByteCount": 42_000,
            "wirePayloadMaterializationCount": 0,
            "wirePayloadMaterializedByteCount": 0,
            "bufferedElementCount": 0,
            "bufferedByteCount": 0,
            "writeInFlightCount": 0,
            "pendingSendCount": 0,
            "activeStreamTaskCount": 1,
            "queueNanoseconds": histogram,
            "writeNanoseconds": histogram,
        },
    }))
    .unwrap();
    ScreenStreamEvent::Statistics(Box::new(payload))
}

fn reconnecting() -> ScreenStreamEvent {
    ScreenStreamEvent::Reconnecting(ScreenStreamReconnect {
        attempt: 1,
        delay_milliseconds: 100,
        cause: TrailClientErrorCode::DaemonUnavailable,
    })
}

fn complete_events() -> Vec<ScreenStreamEvent> {
    vec![
        opened(false, "ios:one"),
        chunk(ScreenStreamChunkKind::Configuration, 1, 900_000_000, 7),
        chunk(ScreenStreamChunkKind::Keyframe, 2, 1_000_000_000, 7),
        ScreenStreamEvent::Ready(ScreenStreamReady { epoch: epoch(7), sequence: 2, geometry: geometry() }),
        chunk(ScreenStreamChunkKind::Delta, 3, 1_016_666_667, 7),
        statistics(),
        reconnecting(),
        opened(true, "ios:one"),
        closed("stream-reconnected", "ios:one", ScreenStreamCloseReason::DaemonShutdown),
    ]
}

fn lines(output: &str) -> Vec<Value> {
    output.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

fn types(output: &str) -> Vec<String> {
    lines(output).iter().map(|line| line["type"].as_str().unwrap().to_owned()).collect()
}

#[test]
fn stream_exposes_device_duration_and_ndjson_flags() {
    let command = parsed(&["stream", "--device", "ios:one", "--duration", "1.25", "--json"]).unwrap();
    assert!(command.contains("StreamCommand"), "{command}");
    assert!(command.contains("device: Some(\"ios:one\")"), "{command}");
    assert!(command.contains("duration_seconds: Some(1.25)"), "{command}");
    assert!(command.contains("json: true"), "{command}");

    let alias = parsed(&["stream", "--duration-seconds", "2"]).unwrap();
    assert!(alias.contains("duration_seconds: Some(2.0)"), "{alias}");
}

#[tokio::test]
async fn an_invalid_duration_fails_before_device_discovery() {
    let backend = StreamBackend::new(Lifecycle::new(Vec::new()));
    assert_eq!(run(&backend, &["stream", "--duration", "0", "--json"]).await, 1);

    assert_eq!(backend.harness.calls(), Vec::<String>::new());
    assert_eq!(backend.lifecycle.close_calls(), 0);
    assert_eq!(backend.harness.json()["error"]["code"], "invalid_argument");
}

#[tokio::test]
async fn an_explicit_device_wins_over_the_environment() {
    let mut backend = StreamBackend::new(Lifecycle::new(terminal_events("ios:explicit")));
    backend.harness = backend.harness.with_variable("TRAIL_DEVICE", "ios:environment");

    assert_eq!(run(&backend, &["stream", "--device", "ios:explicit"]).await, 0);

    assert_eq!(backend.harness.calls(), ["openScreenStream:ios:explicit"]);
    assert_eq!(backend.lifecycle.close_calls(), 1);
}

#[tokio::test]
async fn human_output_summarizes_encoded_units_without_printing_the_payload() {
    let backend = StreamBackend::new(Lifecycle::new(complete_events()));
    assert_eq!(run(&backend, &["stream", "--device", "ios:one"]).await, 0);

    let output = backend.harness.output();
    for expected in [
        "Stream opened for ios:one",
        "Stream ready after first frame",
        "configuration: codec=h264 format=avcc epoch=7 sequence=1 timestamp=900000000ns dimensions=1170x2532 bytes=21.",
        "keyframe: codec=h264 format=avcc epoch=7 sequence=2 timestamp=1000000000ns dimensions=1170x2532 bytes=21.",
        "delta: codec=h264 format=avcc epoch=7 sequence=3 timestamp=1016666667ns dimensions=1170x2532 bytes=21 \
         cadence=60.00fps averageInterval=16666667ns observedFrames=2.",
        "captured=30 encoded=28",
        "dropped=2",
        "bytes=42000 cadence=60.00fps averageInterval=16666667ns observedFrames=2",
        "Stream reconnecting: attempt=1",
    ] {
        assert!(output.contains(expected), "{expected}\n{output}");
    }
    assert!(!output.contains(PAYLOAD));
    assert_eq!(backend.lifecycle.close_calls(), 1);
}

#[tokio::test]
async fn a_daemon_coexistence_notice_warns_once_and_rides_the_first_event() {
    let backend = StreamBackend::new(Lifecycle::new(complete_events()));
    *locked(&backend.harness.notice) = Some(Notice::NewerDaemon);

    assert_eq!(run(&backend, &["stream", "--json"]).await, 0);

    let events = lines(&backend.harness.output());
    assert_eq!(events[0]["notice"], "newer_daemon");
    assert!(events.iter().skip(1).all(|event| event.get("notice").is_none()));
    assert_eq!(backend.harness.errors().matches("warning [newer_daemon]").count(), 1);
}

#[tokio::test]
async fn json_mode_emits_ndjson_metadata_and_excludes_the_binary_payload() {
    let backend = StreamBackend::new(Lifecycle::new(complete_events()));
    assert_eq!(run(&backend, &["stream", "--json"]).await, 0);

    let output = backend.harness.output();
    assert_eq!(
        types(&output),
        [
            "stream.opened",
            "stream.chunk",
            "stream.chunk",
            "stream.ready",
            "stream.chunk",
            "stream.statistics",
            "stream.reconnecting",
            "stream.opened",
            "stream.closed",
        ]
    );
    let events = lines(&output);
    assert!(events.iter().all(|event| event["schemaVersion"] == 1 && event["command"] == "stream"));

    let chunks: Vec<&Value> =
        events.iter().filter(|event| event["type"] == "stream.chunk").map(|event| &event["data"]).collect();
    let field = |name: &str| chunks.iter().map(|chunk| chunk[name].clone()).collect::<Vec<_>>();
    assert_eq!(field("kind"), [json!("configuration"), json!("keyframe"), json!("delta")]);
    assert_eq!(field("epoch"), [json!(7), json!(7), json!(7)]);
    assert_eq!(field("sequence"), [json!(1), json!(2), json!(3)]);
    assert_eq!(
        field("capturedAtMonotonicNanoseconds"),
        [json!(900_000_000), json!(1_000_000_000), json!(1_016_666_667)]
    );
    assert_eq!(field("byteCount"), [json!(21), json!(21), json!(21)]);
    assert_eq!(chunks[0]["geometry"]["width"], 1_170);
    assert_eq!(chunks[0]["geometry"]["height"], 2_532);
    assert!(chunks.iter().all(|chunk| chunk.get("payload").is_none()));
    assert!(chunks[0].get("cadence").is_none());
    assert!(chunks[1].get("cadence").is_none());
    let cadence = &chunks[2]["cadence"];
    assert_eq!(cadence["source"], "captured_frame_timestamps");
    assert_eq!(cadence["observedFrameCount"], 2);
    assert_eq!(cadence["elapsedNanoseconds"], 16_666_667);
    assert_eq!(cadence["averageIntervalNanoseconds"], 16_666_667);
    let frames_per_second = cadence["averageFramesPerSecond"].as_f64().unwrap();
    assert!(frames_per_second > 59.99 && frames_per_second < 60.01);

    let statistics = &events.iter().find(|event| event["type"] == "stream.statistics").unwrap()["data"];
    assert_eq!(statistics["producer"]["capturedFrameCount"], 30);
    assert_eq!(statistics["producer"]["encodedFrameCount"], 28);
    assert_eq!(statistics["subscriber"]["droppedFrameCount"], 2);
    assert_eq!(statistics["cadence"]["observedFrameCount"], 2);
    assert_eq!(statistics["cadence"]["averageIntervalNanoseconds"], 16_666_667);
    assert!(!output.contains(PAYLOAD));
    assert_eq!(backend.lifecycle.close_calls(), 1);
}

#[test]
fn cadence_uses_frame_timestamps_ignores_configuration_and_resets_on_reconnect() {
    let mut tracker = StreamCadenceTracker::default();

    assert_eq!(tracker.observe(&chunk(ScreenStreamChunkKind::Configuration, 1, 900_000_000, 7)), None);
    assert_eq!(tracker.observe(&chunk(ScreenStreamChunkKind::Keyframe, 2, 1_000_000_000, 7)), None);
    let first = tracker.observe(&chunk(ScreenStreamChunkKind::Delta, 3, 1_020_000_000, 7)).unwrap();
    assert_eq!(first.observed_frame_count, 2);
    assert_eq!(first.average_interval_nanoseconds, 20_000_000);
    assert_eq!(first.average_frames_per_second, 50.0);

    assert_eq!(tracker.observe(&reconnecting()), None);
    assert_eq!(tracker.observe(&chunk(ScreenStreamChunkKind::Keyframe, 4, 2_000_000_000, 8)), None);
    let second = tracker.observe(&chunk(ScreenStreamChunkKind::Delta, 5, 2_010_000_000, 8)).unwrap();
    assert_eq!(second.observed_frame_count, 2);
    assert_eq!(second.average_interval_nanoseconds, 10_000_000);
    assert_eq!(second.average_frames_per_second, 100.0);
}

#[tokio::test]
async fn explicit_and_default_durations_close_the_stream_once() {
    for (arguments, duration) in [
        (&["stream", "--json", "--duration", "1.25"][..], Duration::from_millis(1_250)),
        (&["stream", "--json"][..], Duration::from_secs(5)),
    ] {
        let mut backend = StreamBackend::new(Lifecycle::new(vec![opened(false, "ios:one")]));
        backend.harness.duration_never_elapses = false;

        assert_eq!(run(&backend, arguments).await, 0);

        assert_eq!(*locked(&backend.harness.durations), [duration]);
        assert_eq!(backend.lifecycle.close_calls(), 1);
        let output = backend.harness.output();
        // The closing event is read: the consumer outlives the close.
        assert_eq!(types(&output), ["stream.opened", "stream.closed", "stream.stopped"]);
        assert_eq!(lines(&output)[2]["data"]["reason"], "duration_elapsed");
    }
}

#[tokio::test]
async fn an_interrupt_ends_the_stream_and_closes_it_once() {
    let mut backend = StreamBackend::new(Lifecycle::new(vec![opened(false, "ios:one")]));
    let interrupt = Arc::new(tokio::sync::Notify::new());
    interrupt.notify_one();
    backend.harness.interrupt = Some(interrupt);

    assert_eq!(run(&backend, &["stream", "--json"]).await, 0);

    assert_eq!(backend.lifecycle.close_calls(), 1);
    let output = backend.harness.output();
    assert_eq!(types(&output), ["stream.opened", "stream.closed", "stream.stopped"]);
    assert_eq!(lines(&output)[2]["data"]["reason"], "interrupted");
}

#[tokio::test]
async fn a_remote_terminal_closes_once_without_a_stop_event() {
    let backend = StreamBackend::new(Lifecycle::new(terminal_events("ios:one")));
    assert_eq!(run(&backend, &["stream", "--json"]).await, 0);

    assert_eq!(backend.lifecycle.close_calls(), 1);
    assert_eq!(types(&backend.harness.output()), ["stream.opened", "stream.closed"]);
}

#[tokio::test]
async fn a_stream_error_stays_typed_and_still_closes_once() {
    let mut failure = TrailClientError::new(TrailClientErrorCode::DeviceChanged, "The simulator disappeared.");
    failure.retryable = true;
    let backend = StreamBackend::new(Lifecycle::failing(Vec::new(), Some(failure), None));

    assert_eq!(run(&backend, &["stream", "--json"]).await, 1);

    assert_eq!(backend.lifecycle.close_calls(), 1);
    let envelope = backend.harness.json();
    assert_eq!(envelope["type"], "error");
    assert_eq!(envelope["error"]["code"], "device_changed");
    assert_eq!(envelope["error"]["retryable"], true);
}

#[tokio::test]
async fn a_cleanup_failure_is_a_diagnostic_and_never_replaces_the_stream_error() {
    let failure = TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The stream protocol was invalid.");
    let mut close_failure =
        TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The close acknowledgement was unavailable.");
    close_failure.retryable = true;
    let backend = StreamBackend::new(Lifecycle::failing(Vec::new(), Some(failure), Some(close_failure)));

    assert_eq!(run(&backend, &["stream", "--json"]).await, 1);

    assert_eq!(backend.lifecycle.close_calls(), 1);
    assert_eq!(backend.harness.json()["error"]["code"], "protocol_mismatch");
    let errors = backend.harness.errors();
    assert!(errors.contains("diagnostic [cleanup_failed]"), "{errors}");
    assert!(errors.contains("daemon_unavailable"), "{errors}");
}

#[tokio::test]
async fn a_close_that_repeats_the_stream_error_is_not_a_cleanup_failure() {
    let mut failure = TrailClientError::new(
        TrailClientErrorCode::CapabilityUnavailable,
        "The Android Emulator was not started by Trail.",
    );
    failure.correlation_id = "terminal-correlation".to_owned();
    let backend = StreamBackend::new(Lifecycle::failing(Vec::new(), Some(failure.clone()), Some(failure)));

    assert_eq!(run(&backend, &["stream", "--json"]).await, 1);

    assert_eq!(backend.harness.json()["error"]["code"], "capability_unavailable");
    assert!(!backend.harness.errors().contains("cleanup_failed"));
}

#[tokio::test]
async fn an_output_failure_stays_primary_and_closes_once() {
    let mut backend = StreamBackend::new(Lifecycle::new(vec![opened(false, "ios:one")]));
    backend.harness.stream_output_failure =
        Some(TrailClientError::new(TrailClientErrorCode::Internal, "The stream output destination failed."));

    assert_eq!(run(&backend, &["stream", "--json"]).await, 1);

    assert_eq!(backend.lifecycle.close_calls(), 1);
    let envelope = backend.harness.json();
    assert_eq!(envelope["error"]["code"], "internal");
    assert_eq!(envelope["error"]["message"], "The stream output destination failed.");
}
