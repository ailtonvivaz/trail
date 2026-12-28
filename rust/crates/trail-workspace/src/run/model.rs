use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_base::DevicePlatform;
use trail_runtime::SessionClientKind;
use trail_tool_calls::ToolCallObject;

macro_rules! verdict {
    ($(#[$meta:meta])* $name:ident { $($case:ident => $raw:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(rename_all = "lowercase")]
        pub enum $name { $($case),+ }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$case),+];

            pub fn as_str(self) -> &'static str {
                match self { $(Self::$case => $raw),+ }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|verdict| verdict.as_str() == raw)
            }
        }
    };
}

verdict!(ScenarioRunVerdict { Running => "running", Passed => "passed", Failed => "failed", Cancelled => "cancelled" });
verdict!(ScenarioRunStepVerdict {
    Pending => "pending", Running => "running", Passed => "passed", Failed => "failed", Skipped => "skipped",
});

/// What a Run records of each step: `failure` keeps the screen the step read for a step that
/// passed and a fresh screenshot and snapshot for the one that failed; `all` captures a fresh
/// screenshot and snapshot after every step.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScenarioEvidenceMode {
    #[default]
    Failure,
    All,
}

/// ISO 8601 in whole seconds, as `run.json` writes dates.
mod seconds {
    use serde::{Deserialize, Deserializer, Serializer, de::Error as _, ser::Error as _};
    use time::OffsetDateTime;
    use time::format_description::well_known::Rfc3339;

    pub fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
        let whole = date.replace_nanosecond(0).map_err(S::Error::custom)?;
        serializer.serialize_str(&whole.format(&Rfc3339).map_err(S::Error::custom)?)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        OffsetDateTime::parse(&text, &Rfc3339).map_err(D::Error::custom)
    }

    pub mod optional {
        use super::*;

        pub fn serialize<S: Serializer>(date: &Option<OffsetDateTime>, serializer: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(date) => super::serialize(date, serializer),
                None => serializer.serialize_none(),
            }
        }

        pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<OffsetDateTime>, D::Error> {
            super::deserialize(deserializer).map(Some)
        }
    }
}

/// One execution of a Scenario on one device: what `run.json` holds and what the `scenarioRun`
/// topic carries. Provisional shape of the Recording `profile: run`; no compatibility
/// promised.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScenarioRun {
    pub id: String,
    pub scenario: ScenarioRunSource,
    pub device: ScenarioRunDevice,
    pub app: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_by: Option<ScenarioRunStarter>,
    #[serde(with = "seconds")]
    pub started_at: OffsetDateTime,
    #[serde(default, with = "seconds::optional", skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<OffsetDateTime>,
    pub verdict: ScenarioRunVerdict,
    /// A problem of the Run itself, before or between steps (platform mismatch, Session lost).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ScenarioRunFailure>,
    /// How much evidence the Run recorded; absent in a Run written before the choice existed. It is
    /// kept in run.json only: the wire form of a Run does not carry it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub evidence_mode: Option<ScenarioEvidenceMode>,
    pub steps: Vec<ScenarioRunStep>,
}

impl ScenarioRun {
    pub fn is_finished(&self) -> bool {
        self.verdict != ScenarioRunVerdict::Running
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScenarioRunSource {
    pub name: String,
    pub file_name: String,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScenarioRunDevice {
    pub id: String,
    pub platform: DevicePlatform,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScenarioRunFailure {
    pub code: String,
    pub message: String,
}

/// The client that started the Run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScenarioRunStarter {
    pub client_kind: SessionClientKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScenarioRunStep {
    pub index: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// The tool the step calls (`fill`).
    pub tool: String,
    /// The step in a few words, secrets masked: `tap "Save"`.
    pub summary: String,
    /// What the step passes to its tool, as written: `${NAME}` stays a name, never its value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arguments: Option<ToolCallObject>,
    /// The step's own lines in the file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub column: Option<usize>,
    pub verdict: ScenarioRunStepVerdict,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<u64>,
    /// Set when the step failed but the action may have reached the device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effect_uncertain: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved: Option<ScenarioRunResolved>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub evidence: Option<ScenarioRunEvidence>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScenarioRunPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ScenarioRunRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Where the action landed, normalized. Evidence, never a locator.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScenarioRunResolved {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub point: Option<ScenarioRunPoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame_in_screen_points: Option<ScenarioRunRect>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScenarioRunEvidence {
    /// Paths relative to the Run directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screenshot: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<String>,
    /// Why evidence is missing; the step's verdict never depends on it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
