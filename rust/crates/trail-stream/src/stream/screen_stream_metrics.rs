//! Bounded counters and histograms of a screen stream. Every counter saturates.

use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenStreamEpoch;

const BUCKETS: usize = 15;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "HistogramFields", rename_all = "camelCase")]
#[non_exhaustive]
pub struct ScreenStreamDurationHistogram {
    pub sample_count: u64,
    pub total_nanoseconds: u64,
    pub maximum_nanoseconds: u64,
    pub cumulative_bucket_counts: [u64; BUCKETS],
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HistogramFields {
    sample_count: u64,
    total_nanoseconds: u64,
    maximum_nanoseconds: u64,
    cumulative_bucket_counts: Vec<u64>,
}

impl TryFrom<HistogramFields> for ScreenStreamDurationHistogram {
    type Error = TrailError;

    fn try_from(fields: HistogramFields) -> TrailResult<Self> {
        Self::new(
            fields.sample_count,
            fields.total_nanoseconds,
            fields.maximum_nanoseconds,
            &fields.cumulative_bucket_counts,
        )
    }
}

impl Default for ScreenStreamDurationHistogram {
    fn default() -> Self {
        Self::ZERO
    }
}

impl ScreenStreamDurationHistogram {
    pub const UPPER_BOUND_NANOSECONDS: [u64; BUCKETS] = [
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

    pub const ZERO: Self = Self {
        sample_count: 0,
        total_nanoseconds: 0,
        maximum_nanoseconds: 0,
        cumulative_bucket_counts: [0; BUCKETS],
    };

    pub fn new(
        sample_count: u64,
        total_nanoseconds: u64,
        maximum_nanoseconds: u64,
        cumulative_bucket_counts: &[u64],
    ) -> TrailResult<Self> {
        let invalid = || {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A screen-stream histogram requires 15 cumulative buckets whose final count equals sampleCount.",
            )
        };
        let counts: [u64; BUCKETS] = cumulative_bucket_counts.try_into().map_err(|_| invalid())?;
        if counts[BUCKETS - 1] != sample_count || !counts.is_sorted() {
            return Err(invalid());
        }
        Ok(Self {
            sample_count,
            total_nanoseconds,
            maximum_nanoseconds,
            cumulative_bucket_counts: counts,
        })
    }

    pub fn adding(&self, other: &Self) -> Self {
        let mut counts = self.cumulative_bucket_counts;
        for (count, more) in counts.iter_mut().zip(other.cumulative_bucket_counts) {
            *count = ScreenStreamSaturating::add(*count, more);
        }
        Self {
            sample_count: ScreenStreamSaturating::add(self.sample_count, other.sample_count),
            total_nanoseconds: ScreenStreamSaturating::add(
                self.total_nanoseconds,
                other.total_nanoseconds,
            ),
            maximum_nanoseconds: self.maximum_nanoseconds.max(other.maximum_nanoseconds),
            cumulative_bucket_counts: counts,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStreamProducerStatistics {
    pub captured_frame_count: u64,
    pub coalesced_frame_count: u64,
    pub producer_dropped_frame_count: u64,
    pub encoded_frame_count: u64,
    pub keyframe_count: u64,
    pub encoded_byte_count: u64,
    pub stable_pixel_copy_count: u64,
    pub stable_pixel_copied_byte_count: u64,
    pub encoded_payload_materialization_count: u64,
    pub encoded_payload_materialized_byte_count: u64,
    pub active_source_count: u64,
    pub active_encoder_count: u64,
    pub active_subscriber_count: u64,
    pub registered_framebuffer_callback_count: u64,
    pub encode_in_flight_count: u64,
    pub pending_frame_count: u64,
    pub capture_to_encode_start_nanoseconds: ScreenStreamDurationHistogram,
    pub encode_nanoseconds: ScreenStreamDurationHistogram,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStreamSubscriberStatistics {
    pub dropped_frame_count: u64,
    pub resynchronization_count: u64,
    pub buffered_chunk_count: u64,
    pub buffered_byte_count: u64,
    pub awaiting_keyframe_count: u64,
    pub queue_nanoseconds: ScreenStreamDurationHistogram,
    pub first_synchronization_point_nanoseconds: ScreenStreamDurationHistogram,
}

impl ScreenStreamSubscriberStatistics {
    pub fn adding(&self, other: &Self) -> Self {
        Self {
            dropped_frame_count: ScreenStreamSaturating::add(
                self.dropped_frame_count,
                other.dropped_frame_count,
            ),
            resynchronization_count: ScreenStreamSaturating::add(
                self.resynchronization_count,
                other.resynchronization_count,
            ),
            buffered_chunk_count: ScreenStreamSaturating::add(
                self.buffered_chunk_count,
                other.buffered_chunk_count,
            ),
            buffered_byte_count: ScreenStreamSaturating::add(
                self.buffered_byte_count,
                other.buffered_byte_count,
            ),
            awaiting_keyframe_count: ScreenStreamSaturating::add(
                self.awaiting_keyframe_count,
                other.awaiting_keyframe_count,
            ),
            queue_nanoseconds: self.queue_nanoseconds.adding(&other.queue_nanoseconds),
            first_synchronization_point_nanoseconds: self
                .first_synchronization_point_nanoseconds
                .adding(&other.first_synchronization_point_nanoseconds),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStreamTransportStatistics {
    pub written_media_count: u64,
    pub written_media_byte_count: u64,
    pub wire_payload_materialization_count: u64,
    pub wire_payload_materialized_byte_count: u64,
    pub buffered_element_count: u64,
    pub buffered_byte_count: u64,
    pub write_in_flight_count: u64,
    pub pending_send_count: u64,
    pub active_stream_task_count: u64,
    pub queue_nanoseconds: ScreenStreamDurationHistogram,
    pub write_nanoseconds: ScreenStreamDurationHistogram,
}

impl ScreenStreamTransportStatistics {
    pub const ZERO: Self = Self {
        written_media_count: 0,
        written_media_byte_count: 0,
        wire_payload_materialization_count: 0,
        wire_payload_materialized_byte_count: 0,
        buffered_element_count: 0,
        buffered_byte_count: 0,
        write_in_flight_count: 0,
        pending_send_count: 0,
        active_stream_task_count: 0,
        queue_nanoseconds: ScreenStreamDurationHistogram::ZERO,
        write_nanoseconds: ScreenStreamDurationHistogram::ZERO,
    };
}

#[derive(Debug, Clone, Copy, Default)]
pub struct ScreenStreamDurationHistogramAccumulator {
    histogram: ScreenStreamDurationHistogram,
}

impl ScreenStreamDurationHistogramAccumulator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&mut self, duration_nanoseconds: u64) {
        let histogram = &mut self.histogram;
        histogram.sample_count = ScreenStreamSaturating::increment(histogram.sample_count);
        histogram.total_nanoseconds =
            ScreenStreamSaturating::add(histogram.total_nanoseconds, duration_nanoseconds);
        histogram.maximum_nanoseconds = histogram.maximum_nanoseconds.max(duration_nanoseconds);
        for (count, bound) in histogram
            .cumulative_bucket_counts
            .iter_mut()
            .zip(ScreenStreamDurationHistogram::UPPER_BOUND_NANOSECONDS)
        {
            if duration_nanoseconds <= bound {
                *count = ScreenStreamSaturating::increment(*count);
            }
        }
    }

    pub fn snapshot(&self) -> ScreenStreamDurationHistogram {
        self.histogram
    }
}

#[derive(Debug, Default)]
struct ProducerState {
    epoch_raw_value: u64,
    statistics: ScreenStreamProducerStatistics,
    capture_to_encode_start: ScreenStreamDurationHistogramAccumulator,
    encode: ScreenStreamDurationHistogramAccumulator,
}

/// Thread-safe producer accumulator. Cumulative counters and histograms belong to one stream
/// epoch; instantaneous resource gauges describe the live producer and therefore survive an epoch
/// transition.
#[derive(Debug, Default)]
pub struct ScreenStreamProducerMetricsRecorder {
    state: Mutex<ProducerState>,
}

impl ScreenStreamProducerMetricsRecorder {
    pub fn new() -> Self {
        Self::default()
    }

    fn lock(&self) -> MutexGuard<'_, ProducerState> {
        // Every update leaves the counters consistent, so a poisoned lock is still usable.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Advances the metrics epoch and resets its cumulative values. Repeated or stale epochs are
    /// ignored so a delayed callback cannot rewind the accumulator. Physical gauges remain live
    /// because the source and its registered callbacks can span geometry epochs.
    pub fn begin_epoch(&self, epoch: ScreenStreamEpoch) {
        let mut state = self.lock();
        if epoch.raw_value() <= state.epoch_raw_value {
            return;
        }
        let gauges = self::gauges(&state.statistics);
        *state = ProducerState {
            epoch_raw_value: epoch.raw_value(),
            statistics: gauges,
            ..ProducerState::default()
        };
    }

    pub fn record_captured_frame(&self, epoch: ScreenStreamEpoch) {
        self.mutate(epoch.raw_value(), |state| {
            increment(&mut state.statistics.captured_frame_count);
        });
    }

    pub fn record_coalesced_frame(&self, epoch: ScreenStreamEpoch, replaced_pending_frame: bool) {
        self.mutate(epoch.raw_value(), |state| {
            increment(&mut state.statistics.coalesced_frame_count);
            if replaced_pending_frame {
                increment(&mut state.statistics.producer_dropped_frame_count);
            }
        });
    }

    pub fn record_producer_dropped_frame(&self, epoch: ScreenStreamEpoch) {
        self.mutate(epoch.raw_value(), |state| {
            increment(&mut state.statistics.producer_dropped_frame_count);
        });
    }

    pub fn record_encoded_frame(
        &self,
        epoch: ScreenStreamEpoch,
        byte_count: usize,
        is_keyframe: bool,
    ) {
        self.mutate(epoch.raw_value(), |state| {
            let statistics = &mut state.statistics;
            increment(&mut statistics.encoded_frame_count);
            add(&mut statistics.encoded_byte_count, byte_count);
            if is_keyframe {
                increment(&mut statistics.keyframe_count);
            }
        });
    }

    pub fn record_stable_pixel_copy(&self, epoch: ScreenStreamEpoch, byte_count: usize) {
        self.mutate(epoch.raw_value(), |state| {
            increment(&mut state.statistics.stable_pixel_copy_count);
            add(
                &mut state.statistics.stable_pixel_copied_byte_count,
                byte_count,
            );
        });
    }

    pub fn record_encoded_payload_materialization(&self, epoch_raw_value: u64, byte_count: usize) {
        self.mutate(epoch_raw_value, |state| {
            increment(&mut state.statistics.encoded_payload_materialization_count);
            add(
                &mut state.statistics.encoded_payload_materialized_byte_count,
                byte_count,
            );
        });
    }

    pub fn record_capture_to_encode_start(
        &self,
        epoch: ScreenStreamEpoch,
        duration_nanoseconds: u64,
    ) {
        self.mutate(epoch.raw_value(), |state| {
            state.capture_to_encode_start.record(duration_nanoseconds);
        });
    }

    pub fn record_encode(&self, epoch_raw_value: u64, duration_nanoseconds: u64) {
        self.mutate(epoch_raw_value, |state| {
            state.encode.record(duration_nanoseconds)
        });
    }

    pub fn set_active_source(&self, active: bool) {
        self.lock().statistics.active_source_count = u64::from(active);
    }

    pub fn set_active_encoder(&self, active: bool) {
        self.lock().statistics.active_encoder_count = u64::from(active);
    }

    pub fn set_active_subscriber_count(&self, count: usize) {
        self.lock().statistics.active_subscriber_count = clamped(count);
    }

    pub fn set_registered_framebuffer_callback_count(&self, count: usize) {
        self.lock().statistics.registered_framebuffer_callback_count = clamped(count);
    }

    pub fn set_encode_in_flight(&self, active: bool) {
        self.lock().statistics.encode_in_flight_count = u64::from(active);
    }

    pub fn set_pending_frame(&self, pending: bool) {
        self.lock().statistics.pending_frame_count = u64::from(pending);
    }

    pub fn snapshot(&self, epoch: ScreenStreamEpoch) -> ScreenStreamProducerStatistics {
        let state = self.lock();
        if state.epoch_raw_value != epoch.raw_value() {
            return gauges(&state.statistics);
        }
        ScreenStreamProducerStatistics {
            capture_to_encode_start_nanoseconds: state.capture_to_encode_start.snapshot(),
            encode_nanoseconds: state.encode.snapshot(),
            ..state.statistics
        }
    }

    fn mutate(&self, epoch_raw_value: u64, body: impl FnOnce(&mut ProducerState)) {
        let mut state = self.lock();
        if state.epoch_raw_value == epoch_raw_value {
            body(&mut state);
        }
    }
}

/// Only the live resource gauges of `statistics`; everything cumulative is zero.
fn gauges(statistics: &ScreenStreamProducerStatistics) -> ScreenStreamProducerStatistics {
    ScreenStreamProducerStatistics {
        active_source_count: statistics.active_source_count,
        active_encoder_count: statistics.active_encoder_count,
        active_subscriber_count: statistics.active_subscriber_count,
        registered_framebuffer_callback_count: statistics.registered_framebuffer_callback_count,
        encode_in_flight_count: statistics.encode_in_flight_count,
        pending_frame_count: statistics.pending_frame_count,
        ..ScreenStreamProducerStatistics::default()
    }
}

fn increment(value: &mut u64) {
    *value = ScreenStreamSaturating::increment(*value);
}

fn add(value: &mut u64, byte_count: usize) {
    *value = ScreenStreamSaturating::add(*value, clamped(byte_count));
}

fn clamped(value: usize) -> u64 {
    u64::try_from(value).unwrap_or(u64::MAX)
}

pub struct ScreenStreamSaturating;

impl ScreenStreamSaturating {
    pub fn increment(value: u64) -> u64 {
        value.saturating_add(1)
    }

    pub fn add(lhs: u64, rhs: u64) -> u64 {
        lhs.saturating_add(rhs)
    }

    pub fn elapsed(start: u64, end: u64) -> u64 {
        end.saturating_sub(start)
    }
}
