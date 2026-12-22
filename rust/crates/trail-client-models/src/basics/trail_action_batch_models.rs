//! Action batches: several tool calls run as one.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{SynchronizationResult, Timestamp};

/// One step of an action batch: a tool name with that tool's arguments, as the MCP tool takes them,
/// plus the optional `title` and `timeout` keys.
pub type TrailActionBatchStep = BTreeMap<String, Value>;

crate::wire_enum! {
    TrailActionBatchVerdict {
        Running => "running",
        Passed => "passed",
        Failed => "failed",
        Cancelled => "cancelled",
    }
}

crate::wire_enum! {
    TrailActionBatchStepVerdict {
        Pending => "pending",
        Running => "running",
        Passed => "passed",
        Failed => "failed",
        Skipped => "skipped",
    }
}

/// How one step ended, in one line.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailActionBatchStepResult {
    pub index: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub tool: String,
    pub summary: String,
    pub verdict: TrailActionBatchStepVerdict,
    /// `sync_timeout`, `assertion_failed`, `cancelled` or the tool's own error code.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<i64>,
    /// The input may have reached the device before the step failed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effect_uncertain: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

/// A batch as the daemon answers it: a line per step, the step that stopped it and the screen after
/// the last step that ran.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailActionBatchResult {
    #[serde(rename = "batchId")]
    pub batch_id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub verdict: TrailActionBatchVerdict,
    #[serde(rename = "startedAt")]
    pub started_at: Timestamp,
    #[serde(rename = "finishedAt", skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<Timestamp>,
    #[serde(rename = "stoppedAt", skip_serializing_if = "Option::is_none")]
    pub stopped_at: Option<i64>,
    pub steps: Vec<TrailActionBatchStepResult>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub synchronization: Option<SynchronizationResult>,
}

/// A batch with the full answer of each step that ran, as that step's own call would have given it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailActionBatchDetail {
    pub result: TrailActionBatchResult,
    /// One object per step that ran, keyed as in the contract (`index`, `receipt`,
    /// `synchronization`, `scroll`, `element`, `applicationOperation`, `applicationId`).
    pub steps: Vec<Value>,
}

/// An assertion's answer: whether the element condition held within the timeout, and the screen
/// read.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailElementAssertion {
    pub passed: bool,
    pub synchronization: SynchronizationResult,
}
