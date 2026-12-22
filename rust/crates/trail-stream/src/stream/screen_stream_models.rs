//! Encoded screen chunks, their statistics and how a stream ends.

use bytes::Bytes;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenGeometry, ScreenStreamEpoch};

use super::screen_stream_metrics::{
    ScreenStreamProducerStatistics, ScreenStreamSubscriberStatistics,
    ScreenStreamTransportStatistics,
};

pub struct ScreenStreamLimits;

impl ScreenStreamLimits {
    pub const MAXIMUM_PAYLOAD_BYTES: usize = 8 * 1_024 * 1_024;
    pub const MAXIMUM_MAILBOX_BYTES: usize = 1_024 * 1_024;
    pub const MAXIMUM_MAILBOX_CHUNKS: usize = 8;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ScreenStreamCodec {
    #[serde(rename = "h264")]
    H264,
    /// A physical iPhone's native display stream. With `avcc` framing the configuration chunk
    /// carries an HEVCDecoderConfigurationRecord (hvcC).
    #[serde(rename = "hevc")]
    Hevc,
}

impl ScreenStreamCodec {
    pub const ALL: [Self; 2] = [Self::H264, Self::Hevc];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::Hevc => "hevc",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ScreenStreamFormat {
    #[serde(rename = "avcc")]
    Avcc,
    #[serde(rename = "annexb")]
    AnnexB,
}

impl ScreenStreamFormat {
    pub const ALL: [Self; 2] = [Self::Avcc, Self::AnnexB];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Avcc => "avcc",
            Self::AnnexB => "annexb",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScreenStreamChunkKind {
    Configuration,
    Keyframe,
    Delta,
}

impl ScreenStreamChunkKind {
    pub const ALL: [Self; 3] = [Self::Configuration, Self::Keyframe, Self::Delta];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Configuration => "configuration",
            Self::Keyframe => "keyframe",
            Self::Delta => "delta",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// One encoded chunk. The payload is shared: cloning a chunk never copies its bytes.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct EncodedScreenChunk {
    pub kind: ScreenStreamChunkKind,
    pub codec: ScreenStreamCodec,
    pub format: ScreenStreamFormat,
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub payload: Bytes,
}

impl EncodedScreenChunk {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        kind: ScreenStreamChunkKind,
        codec: ScreenStreamCodec,
        format: ScreenStreamFormat,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        captured_at_monotonic_nanoseconds: u64,
        geometry: ScreenGeometry,
        payload: Bytes,
    ) -> TrailResult<Self> {
        if sequence == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A screen stream sequence must be positive.",
            ));
        }
        if payload.is_empty() || payload.len() > ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A screen stream payload must be non-empty and bounded.",
            )
            .detail(
                "maximumBytes",
                ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES.to_string(),
            ));
        }
        Ok(Self {
            kind,
            codec,
            format,
            epoch,
            sequence,
            captured_at_monotonic_nanoseconds,
            geometry,
            payload,
        })
    }
}

/// An epoch is written as its bare positive number, and a zero is refused on the way in.
mod epoch_number {
    use super::*;

    pub fn serialize<S: Serializer>(
        epoch: &ScreenStreamEpoch,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        serializer.serialize_u64(epoch.raw_value())
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<ScreenStreamEpoch, D::Error> {
        ScreenStreamEpoch::new(u64::deserialize(deserializer)?).map_err(serde::de::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStreamStatistics {
    pub sampled_at_monotonic_nanoseconds: u64,
    #[serde(with = "epoch_number")]
    pub epoch: ScreenStreamEpoch,
    pub producer: ScreenStreamProducerStatistics,
    pub subscriber: ScreenStreamSubscriberStatistics,
    pub transport: ScreenStreamTransportStatistics,
}

impl ScreenStreamStatistics {
    /// A runtime snapshot: its transport counters are zero.
    pub fn new(
        sampled_at_monotonic_nanoseconds: u64,
        epoch: ScreenStreamEpoch,
        producer: ScreenStreamProducerStatistics,
        subscriber: ScreenStreamSubscriberStatistics,
    ) -> Self {
        Self {
            sampled_at_monotonic_nanoseconds,
            epoch,
            producer,
            subscriber,
            transport: ScreenStreamTransportStatistics::ZERO,
        }
    }

    /// The daemon composes its bounded writer statistics without rebuilding or mutating
    /// producer/subscriber measurements.
    pub fn with_transport(&self, transport: ScreenStreamTransportStatistics) -> Self {
        Self {
            transport,
            ..self.clone()
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamEvent {
    Chunk(EncodedScreenChunk),
    Statistics(Box<ScreenStreamStatistics>),
    /// A multi-panel device's other panel while it draws (a fold lights one panel as the other
    /// goes dark): its own H.264 sequence, best effort, in the panel's native buffer layout.
    Companion(EncodedScreenChunk),
}

/// Declares whether a failed stream terminal invalidates the shared producer generation or only
/// the affected subscriber. This distinction is lifecycle-significant: subscriber backpressure
/// must never tear down a healthy Session shared by other owners.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenStreamTerminalDisposition {
    ProducerFailure,
    SubscriberFailure,
}

impl ScreenStreamTerminalDisposition {
    pub const ALL: [Self; 2] = [Self::ProducerFailure, Self::SubscriberFailure];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ProducerFailure => "producer_failure",
            Self::SubscriberFailure => "subscriber_failure",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamTerminal {
    pub disposition: ScreenStreamTerminalDisposition,
    pub error: TrailError,
}

impl ScreenStreamTerminal {
    pub fn new(disposition: ScreenStreamTerminalDisposition, error: TrailError) -> Self {
        Self { disposition, error }
    }

    pub fn producer_failure(error: TrailError) -> Self {
        Self::new(ScreenStreamTerminalDisposition::ProducerFailure, error)
    }

    pub fn subscriber_failure(error: TrailError) -> Self {
        Self::new(ScreenStreamTerminalDisposition::SubscriberFailure, error)
    }
}

impl std::fmt::Display for ScreenStreamTerminal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.disposition.as_str(), self.error)
    }
}

impl std::error::Error for ScreenStreamTerminal {}
