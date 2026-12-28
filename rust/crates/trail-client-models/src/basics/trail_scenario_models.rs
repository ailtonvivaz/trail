//! Scenarios and their runs. The client never parses a Scenario: the daemon is the one authority for
//! the CLI, the MCP server and the apps. These are the wire results as public values.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{Timestamp, TrailClientKind};

/// What a Run records for each step: `failure` (the default) the snapshot of the screen a passed
/// step already read and a fresh screenshot and snapshot for the one that failed; `all` a fresh
/// screenshot and snapshot after every step.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TrailScenarioEvidence {
    #[default]
    Failure,
    All,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioDiagnostic {
    pub line: i64,
    pub column: i64,
    pub path: String,
    pub code: String,
    pub message: String,
    /// The limit crossed, when `code` is `tooLarge`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub limit: Option<TrailScenarioLimit>,
}

impl TrailScenarioDiagnostic {
    /// `file:line:column: message`, the form editors and terminals link.
    pub fn formatted(&self, file_name: &str) -> String {
        format!("{file_name}:{}:{}: {}", self.line, self.column, self.message)
    }
}

/// A limit a Scenario file crosses. `kind` is `fileSize`, `nesting`, `aliases`, `text`, `nodes`,
/// `steps` or `variables`; `fileSize` and `text` count UTF-8 bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioLimit {
    pub kind: String,
    pub maximum: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailScenarioVariable {
    pub name: String,
    pub required: bool,
    pub secret: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub has_default: Option<bool>,
    /// The file's default; absent for a secret variable.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_value: Option<String>,
}

/// One step before it runs: what it calls, with what, and its own lines in the file.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioStepCall {
    pub index: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub tool: String,
    pub summary: String,
    /// As written, `timeout` included; a variable stays `${NAME}`.
    pub arguments: BTreeMap<String, Value>,
    pub source: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailScenarioSummary {
    pub name: String,
    pub app: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    pub steps: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub erases_data_for: Option<Vec<String>>,
    pub variables: Vec<TrailScenarioVariable>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_calls: Option<Vec<TrailScenarioStepCall>>,
}

impl TrailScenarioSummary {
    /// Without the step list, which whoever holds the file already has.
    pub fn brief(&self) -> Self {
        Self { step_calls: None, ..self.clone() }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioValidation {
    pub valid: bool,
    pub diagnostics: Vec<TrailScenarioDiagnostic>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub summary: Option<TrailScenarioSummary>,
}

impl TrailScenarioValidation {
    pub fn brief(&self) -> Self {
        Self {
            summary: self.summary.as_ref().map(TrailScenarioSummary::brief),
            valid: self.valid,
            diagnostics: self.diagnostics.clone(),
        }
    }

    pub fn erasure_warning(&self) -> String {
        match self.summary.as_ref().and_then(|summary| summary.erases_data_for.as_ref()) {
            Some(apps) if !apps.is_empty() => {
                format!(" This Scenario erases app data for {}.", apps.join(", "))
            }
            _ => String::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioRunSource {
    pub name: String,
    #[serde(rename = "fileName")]
    pub file_name: String,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioRunDevice {
    pub id: String,
    pub platform: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

/// The client that started the Run.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailScenarioRunStarter {
    pub client_kind: TrailClientKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioRunFailure {
    pub code: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioRunPoint {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioRunRect {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioRunResolved {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub point: Option<TrailScenarioRunPoint>,
    #[serde(rename = "frameInScreenPoints", skip_serializing_if = "Option::is_none")]
    pub frame_in_screen_points: Option<TrailScenarioRunRect>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailScenarioRunEvidence {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screenshot: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailScenarioRunStep {
    pub index: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// The tool the step calls (`fill`).
    pub tool: String,
    pub summary: String,
    /// As written: a variable stays `${NAME}`, a secret never shows.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub arguments: Option<BTreeMap<String, Value>>,
    /// The step's own lines in the file.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<i64>,
    /// `pending`, `running`, `passed`, `failed`, `skipped`.
    pub verdict: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effect_uncertain: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolved: Option<TrailScenarioRunResolved>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub evidence: Option<TrailScenarioRunEvidence>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailScenarioRun {
    pub id: String,
    pub scenario: TrailScenarioRunSource,
    pub device: TrailScenarioRunDevice,
    pub app: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_by: Option<TrailScenarioRunStarter>,
    pub started_at: Timestamp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<Timestamp>,
    /// `running`, `passed`, `failed`, `cancelled`.
    pub verdict: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<TrailScenarioRunFailure>,
    pub steps: Vec<TrailScenarioRunStep>,
}

impl TrailScenarioRun {
    pub fn is_finished(&self) -> bool {
        self.verdict != "running"
    }

    pub fn passed(&self) -> bool {
        self.verdict == "passed"
    }
}

/// A Run and the folder on the Mac that holds its run.json and evidence (absent in the `scenarioRun`
/// topic).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioRunResult {
    pub run: TrailScenarioRun,
    #[serde(rename = "runDirectory", skip_serializing_if = "Option::is_none")]
    pub run_directory: Option<String>,
}

impl TrailScenarioRunResult {
    /// Without what each step was written with: the CLI and the MCP server answer with this.
    pub fn brief(&self) -> Self {
        let mut copy = self.clone();
        for step in &mut copy.run.steps {
            step.arguments = None;
            step.source = None;
        }
        copy
    }
}

/// How a call names a Run: by its id, or by the device it runs (or last ran) on.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TrailScenarioRunSelector {
    Run(String),
    Device(String),
}

impl TrailScenarioRunSelector {
    pub fn run_id(&self) -> Option<&str> {
        match self {
            Self::Run(id) => Some(id),
            Self::Device(_) => None,
        }
    }

    pub fn device_id(&self) -> Option<&str> {
        match self {
            Self::Device(id) => Some(id),
            Self::Run(_) => None,
        }
    }
}

/// What starting a Run answers: the Run when it started, else the file's diagnostics.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailScenarioRunStart {
    pub diagnostics: Vec<TrailScenarioDiagnostic>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub run: Option<TrailScenarioRun>,
    #[serde(rename = "runDirectory", skip_serializing_if = "Option::is_none")]
    pub run_directory: Option<String>,
}
