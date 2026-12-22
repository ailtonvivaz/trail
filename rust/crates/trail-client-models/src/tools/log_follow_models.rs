//! A live log follow.

use serde::{Deserialize, Serialize};

use super::log_models::{LogBackfillScope, LogEntry};
use crate::SessionSnapshot;

crate::wire_enum! {
    LogFollowDropReason {
        BufferOverflow => "buffer_overflow",
        MalformedSourceLine => "malformed_source_line",
        OversizedSourceLine => "oversized_source_line",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct LogFollowOpened {
    pub session: SessionSnapshot,
    pub scope: LogBackfillScope,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum LogFollowEvent {
    Entry {
        sequence: u64,
        entry: Box<LogEntry>,
    },
    Dropped {
        sequence: u64,
        count: i64,
        reason: LogFollowDropReason,
    },
    Closed {
        sequence: u64,
        reason: String,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drop_reasons_have_the_wire_values() {
        assert_eq!(
            LogFollowDropReason::from_raw("oversized_source_line"),
            Some(LogFollowDropReason::OversizedSourceLine)
        );
        assert_eq!(
            LogFollowDropReason::BufferOverflow.as_str(),
            "buffer_overflow"
        );
    }
}
