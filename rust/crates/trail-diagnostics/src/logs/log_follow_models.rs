use crate::logs::{LogBackfillLimits, LogBackfillRequest, LogBackfillScope, LogEntry, LogSource};
use crate::subscription::Subscription;
use serde::{Deserialize, Deserializer, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub struct LogFollowLimits;

impl LogFollowLimits {
    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = LogBackfillLimits::MAXIMUM_APPLICATION_ID_BYTES;
    pub const MAXIMUM_BUFFERED_EVENTS: usize = 256;
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
pub struct LogFollowRequest {
    pub scope: LogBackfillScope,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// Only entries from this source; `None` follows every source the app has.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<LogSource>,
}

impl LogFollowRequest {
    pub fn new(
        scope: LogBackfillScope,
        application_id: Option<String>,
        source: Option<LogSource>,
    ) -> TrailResult<Self> {
        // The scope and application rules are the backfill's, so there is one bundle-ID grammar.
        // The finite-only bounds are fixed valid sentinels here.
        let validated = LogBackfillRequest::new(scope, application_id, 1, 1, source)?;
        Ok(Self { scope: validated.scope, application_id: validated.application_id, source: validated.source })
    }
}

impl<'de> Deserialize<'de> for LogFollowRequest {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            scope: LogBackfillScope,
            #[serde(rename = "applicationId")]
            application_id: Option<String>,
            source: Option<LogSource>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.scope, raw.application_id, raw.source).map_err(|error| serde::de::Error::custom(error.message))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogFollowDropReason {
    BufferOverflow,
    MalformedSourceLine,
    OversizedSourceLine,
}

impl LogFollowDropReason {
    pub const ALL: [Self; 3] = [Self::BufferOverflow, Self::MalformedSourceLine, Self::OversizedSourceLine];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::BufferOverflow => "buffer_overflow",
            Self::MalformedSourceLine => "malformed_source_line",
            Self::OversizedSourceLine => "oversized_source_line",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct LogFollowDrop {
    pub count: i64,
    pub reason: LogFollowDropReason,
}

impl LogFollowDrop {
    pub fn new(count: i64, reason: LogFollowDropReason) -> TrailResult<Self> {
        if count <= 0 {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A log follow drop count must be positive.")
                .detail("field", "count"));
        }
        Ok(Self { count, reason })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
// Events move one at a time through a bounded stream; boxing would only add an allocation.
#[allow(clippy::large_enum_variant)]
pub enum LogFollowProviderEvent {
    Entry(LogEntry),
    Dropped(LogFollowDrop),
}

/// One native forward-only log producer. Closing is idempotent at the provider boundary.
pub type LogFollowProviderSubscription = Subscription<LogFollowProviderEvent>;
