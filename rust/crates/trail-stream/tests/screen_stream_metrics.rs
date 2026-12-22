use trail_stream::{
    ScreenStreamDurationHistogram, ScreenStreamDurationHistogramAccumulator, ScreenStreamEpoch,
    ScreenStreamProducerMetricsRecorder, ScreenStreamProducerStatistics, ScreenStreamSaturating,
    ScreenStreamStatistics, ScreenStreamSubscriberStatistics, ScreenStreamTransportStatistics,
};

#[test]
fn a_histogram_uses_the_fixed_inclusive_cumulative_buckets() {
    let expected: [u64; 15] = [
        1_000_000,
        2_000_000,
        4_000_000,
        8_000_000,
        16_000_000,
        33_000_000,
        50_000_000,
        100_000_000,
        150_000_000,
        250_000_000,
        500_000_000,
        1_000_000_000,
        3_000_000_000,
        10_000_000_000,
        u64::MAX,
    ];
    assert_eq!(
        ScreenStreamDurationHistogram::UPPER_BOUND_NANOSECONDS,
        expected
    );

    let mut accumulator = ScreenStreamDurationHistogramAccumulator::new();
    for bound in expected {
        accumulator.record(bound);
    }
    let snapshot = accumulator.snapshot();

    assert_eq!(snapshot.sample_count, 15);
    assert_eq!(
        snapshot.cumulative_bucket_counts.to_vec(),
        (1..=15).collect::<Vec<u64>>()
    );
    assert_eq!(snapshot.total_nanoseconds, u64::MAX);
    assert_eq!(snapshot.maximum_nanoseconds, u64::MAX);
}

#[test]
fn histograms_and_counters_saturate_without_wrapping() {
    let saturated =
        ScreenStreamDurationHistogram::new(u64::MAX, u64::MAX, u64::MAX, &[u64::MAX; 15]).unwrap();
    let one = ScreenStreamDurationHistogram::new(1, 1, 1, &[1; 15]).unwrap();

    let combined = saturated.adding(&one);

    assert_eq!(combined, saturated);
    assert_eq!(ScreenStreamSaturating::increment(u64::MAX), u64::MAX);
    assert_eq!(ScreenStreamSaturating::add(u64::MAX, 1), u64::MAX);
    assert_eq!(ScreenStreamSaturating::elapsed(2, 1), 0);
}

#[test]
fn a_histogram_requires_fifteen_cumulative_buckets_ending_at_the_sample_count() {
    assert!(ScreenStreamDurationHistogram::new(1, 1, 1, &[0; 15]).is_err());
    assert!(ScreenStreamDurationHistogram::new(1, 1, 1, &[1; 14]).is_err());
    let mut falling = [1; 15];
    falling[0] = 2;
    assert!(ScreenStreamDurationHistogram::new(1, 1, 1, &falling).is_err());

    let decoded = serde_json::from_str::<ScreenStreamDurationHistogram>(
        r#"{"sampleCount":1,"totalNanoseconds":1,"maximumNanoseconds":1,"cumulativeBucketCounts":[1]}"#,
    );
    assert!(decoded.is_err());
}

#[test]
fn statistics_keep_their_wire_keys_and_refuse_a_zero_epoch() {
    let statistics = ScreenStreamStatistics::new(
        42,
        ScreenStreamEpoch::new(4).unwrap(),
        ScreenStreamProducerStatistics::default(),
        ScreenStreamSubscriberStatistics::default(),
    );
    let mut json = serde_json::to_value(&statistics).unwrap();
    assert_eq!(json["sampledAtMonotonicNanoseconds"], 42);
    assert_eq!(json["epoch"], 4);
    assert_eq!(json["producer"]["encodeInFlightCount"], 0);
    assert_eq!(json["transport"]["writeNanoseconds"]["sampleCount"], 0);
    assert_eq!(
        serde_json::from_value::<ScreenStreamStatistics>(json.clone()).unwrap(),
        statistics
    );

    json["epoch"] = 0.into();
    assert!(serde_json::from_value::<ScreenStreamStatistics>(json).is_err());
}

#[test]
fn producer_metrics_grow_within_an_epoch_and_reset_only_when_the_epoch_advances() {
    let first_epoch = ScreenStreamEpoch::new(1).unwrap();
    let second_epoch = ScreenStreamEpoch::new(2).unwrap();
    let recorder = ScreenStreamProducerMetricsRecorder::new();
    recorder.begin_epoch(first_epoch);
    recorder.set_active_source(true);
    recorder.set_active_encoder(true);
    recorder.set_active_subscriber_count(2);
    recorder.set_registered_framebuffer_callback_count(1);
    recorder.set_encode_in_flight(true);
    recorder.set_pending_frame(true);
    recorder.record_captured_frame(first_epoch);
    recorder.record_encoded_frame(first_epoch, 10, true);
    recorder.record_capture_to_encode_start(first_epoch, 4_000_000);

    let first = recorder.snapshot(first_epoch);
    recorder.record_captured_frame(first_epoch);
    recorder.record_coalesced_frame(first_epoch, true);
    let advanced = recorder.snapshot(first_epoch);

    assert!(advanced.captured_frame_count >= first.captured_frame_count);
    assert!(advanced.encoded_frame_count >= first.encoded_frame_count);
    assert!(advanced.encoded_byte_count >= first.encoded_byte_count);
    assert_eq!(advanced.coalesced_frame_count, 1);
    assert_eq!(advanced.producer_dropped_frame_count, 1);
    assert_eq!(advanced.capture_to_encode_start_nanoseconds.sample_count, 1);

    recorder.begin_epoch(second_epoch);
    let reset = recorder.snapshot(second_epoch);
    assert_eq!(
        reset,
        ScreenStreamProducerStatistics {
            active_source_count: 1,
            active_encoder_count: 1,
            active_subscriber_count: 2,
            registered_framebuffer_callback_count: 1,
            encode_in_flight_count: 1,
            pending_frame_count: 1,
            ..ScreenStreamProducerStatistics::default()
        }
    );

    recorder.begin_epoch(first_epoch);
    recorder.record_captured_frame(first_epoch);
    assert_eq!(recorder.snapshot(second_epoch), reset);

    recorder.record_captured_frame(second_epoch);
    assert_eq!(recorder.snapshot(second_epoch).captured_frame_count, 1);
}

#[test]
fn subscriber_aggregates_saturate_and_transport_composes_over_a_zero_snapshot() {
    let histogram = ScreenStreamDurationHistogram::new(1, 8, 8, &[1; 15]).unwrap();
    let aggregate = ScreenStreamSubscriberStatistics {
        dropped_frame_count: u64::MAX,
        resynchronization_count: 1,
        buffered_chunk_count: 2,
        buffered_byte_count: 3,
        awaiting_keyframe_count: 1,
        queue_nanoseconds: histogram,
        first_synchronization_point_nanoseconds: histogram,
    }
    .adding(&ScreenStreamSubscriberStatistics {
        dropped_frame_count: 1,
        resynchronization_count: 2,
        buffered_chunk_count: 3,
        buffered_byte_count: 4,
        awaiting_keyframe_count: 1,
        queue_nanoseconds: histogram,
        first_synchronization_point_nanoseconds: histogram,
    });

    assert_eq!(aggregate.dropped_frame_count, u64::MAX);
    assert_eq!(aggregate.resynchronization_count, 3);
    assert_eq!(aggregate.buffered_chunk_count, 5);
    assert_eq!(aggregate.buffered_byte_count, 7);
    assert_eq!(aggregate.awaiting_keyframe_count, 2);
    assert_eq!(aggregate.queue_nanoseconds.sample_count, 2);
    assert_eq!(aggregate.queue_nanoseconds.cumulative_bucket_counts[14], 2);

    let epoch = ScreenStreamEpoch::new(4).unwrap();
    let producer = ScreenStreamProducerStatistics {
        encoded_frame_count: 3,
        ..ScreenStreamProducerStatistics::default()
    };
    let runtime = ScreenStreamStatistics::new(42, epoch, producer, aggregate);
    assert_eq!(runtime.transport, ScreenStreamTransportStatistics::ZERO);

    let transport = ScreenStreamTransportStatistics {
        written_media_count: 2,
        written_media_byte_count: 100,
        active_stream_task_count: 1,
        write_nanoseconds: histogram,
        ..ScreenStreamTransportStatistics::ZERO
    };
    let composed = runtime.with_transport(transport);

    assert_eq!(composed.sampled_at_monotonic_nanoseconds, 42);
    assert_eq!(composed.epoch, runtime.epoch);
    assert_eq!(composed.producer, runtime.producer);
    assert_eq!(composed.subscriber, runtime.subscriber);
    assert_eq!(composed.transport, transport);
    assert_eq!(runtime.transport, ScreenStreamTransportStatistics::ZERO);
}
