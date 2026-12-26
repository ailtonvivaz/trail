//! What the tool definitions share: the device property and the hints.

use std::path::{Component, Path, PathBuf};

use serde::Deserialize;
use serde_json::{Map, Value};
use trail_client_models::{
    CompletionOptions, ElementQuery, ElementQuerySource, ElementWaitCondition, ElementWaitUntil, InputCompletionPolicy,
    PerceptionRole, SynchronizationMode, SynchronizationSignal,
};

use crate::arguments::{self, TrailMcpArgumentError};
use crate::result::ToolFailure;
use crate::schema;
use crate::tool::Annotations;

pub const DEVICE_ID_DESCRIPTION: &str =
    "ID, short reference, exact name or unique platform. Overrides the session default for this call.";

pub fn device_id_schema() -> Value {
    schema::described_string(DEVICE_ID_DESCRIPTION)
}

/// A query written as text, like the CLI's argument: `@e3` names an element of the last screen read,
/// any other text is the element's value. Rewritten as the query object every tool reads, at `query`,
/// `within` and `until.query`.
pub fn text_queries(mut arguments: Map<String, Value>) -> Map<String, Value> {
    for key in ["query", "within"] {
        if let Some(value) = arguments.get_mut(key) {
            *value = query_object(value.take());
        }
    }
    if let Some(Value::Object(until)) = arguments.get_mut("until")
        && let Some(query) = until.get_mut("query")
    {
        *query = query_object(query.take());
    }
    arguments
}

/// `@e3`: the sigil of an element of the last screen read, and nothing else after it.
pub fn is_element_reference(text: &str) -> bool {
    text.strip_prefix("@e").is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit()))
}

pub fn query_object(value: Value) -> Value {
    match value {
        Value::String(text) if !text.is_empty() => {
            if is_element_reference(&text) {
                serde_json::json!({ "elementId": text[1..] })
            } else {
                serde_json::json!({ "value": text })
            }
        }
        other => other,
    }
}

/// Every published tool states all four hints explicitly: a client treats a missing one as the
/// protocol default (destructive, not idempotent, open world).
///
/// `open_world_hint` is "this tool talks to entities outside the local system". Trail's tools only
/// reach the device it drives, the local daemon and files on this computer, so every helper says
/// `false`.
pub fn read_only_annotations(title: &str) -> Annotations {
    Annotations {
        title: Some(title.into()),
        read_only_hint: true,
        destructive_hint: false,
        idempotent_hint: true,
        open_world_hint: false,
    }
}

/// Every changing tool states both hints on purpose: `destructive` only when an operation deletes
/// something saved (an app's data, a Capture, a stored place), `idempotent` only when repeating every
/// operation with the same arguments is safe. Clients act on them.
pub fn mutating_annotations(title: &str, destructive: bool, idempotent: bool) -> Annotations {
    Annotations {
        title: Some(title.into()),
        read_only_hint: false,
        destructive_hint: destructive,
        idempotent_hint: idempotent,
        open_world_hint: false,
    }
}

/// How a tool names an element of the screen.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QueryArguments {
    pub value: Option<String>,
    pub label: Option<String>,
    pub accessibility_identifier: Option<String>,
    pub role: Option<PerceptionRole>,
    pub index: Option<i64>,
    pub element_id: Option<String>,
}

pub const QUERY_KEYS: &[&str] = &["value", "label", "accessibilityIdentifier", "role", "index", "elementId"];

impl QueryArguments {
    pub fn query(self) -> Result<ElementQuery, ToolFailure> {
        Ok(ElementQuery::new(ElementQuerySource {
            value: self.value,
            label: self.label,
            accessibility_identifier: self.accessibility_identifier,
            role: self.role,
            index: self.index,
            element_id: self.element_id,
        })?)
    }
}

/// The element a scroll or an action waits for, and what about it.
#[derive(Debug, Clone, Deserialize)]
pub struct UntilArguments {
    pub query: QueryArguments,
    pub until: Option<ElementWaitUntil>,
    pub text: Option<String>,
}

impl UntilArguments {
    pub fn condition(self) -> Result<ElementWaitCondition, ToolFailure> {
        let until = self.until.unwrap_or(match self.text {
            None => ElementWaitUntil::Actionable,
            Some(_) => ElementWaitUntil::HasText,
        });
        Ok(ElementWaitCondition::new(self.query.query()?, until, self.text)?)
    }

    /// Refuses a key the condition or its query does not take.
    pub fn check_keys(value: &Value) -> Result<(), TrailMcpArgumentError> {
        let until = arguments::object(Some(value), "until", &["query", "until", "text"])?;
        arguments::object(until.get("query"), "until.query", QUERY_KEYS)?;
        Ok(())
    }
}

/// The knobs of a wait. An omitted one takes the client's default, exactly as in the CLI.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PolicyKnobs {
    pub signal: Option<SynchronizationSignal>,
    pub timeout_milliseconds: Option<u64>,
    pub poll_interval_milliseconds: Option<u64>,
    pub quiet_window_milliseconds: Option<u64>,
    pub visual_difference_threshold_permille: Option<u16>,
}

impl PolicyKnobs {
    pub fn policy(
        &self,
        mode: SynchronizationMode,
        application_id: Option<String>,
    ) -> Result<InputCompletionPolicy, ToolFailure> {
        let defaults = CompletionOptions::new(mode);
        Ok(InputCompletionPolicy::new(CompletionOptions {
            mode,
            signal: self.signal.unwrap_or(defaults.signal),
            application_id,
            timeout_milliseconds: self.timeout_milliseconds.unwrap_or(defaults.timeout_milliseconds),
            poll_interval_milliseconds: self.poll_interval_milliseconds.unwrap_or(defaults.poll_interval_milliseconds),
            quiet_window_milliseconds: self.quiet_window_milliseconds.unwrap_or(defaults.quiet_window_milliseconds),
            visual_difference_threshold_permille: self
                .visual_difference_threshold_permille
                .unwrap_or(defaults.visual_difference_threshold_permille),
        })?)
    }
}

/// An absolute path without its `.` and `..`, or nothing when `path` is relative to a directory the
/// caller cannot know: the server's own.
pub fn absolute_path(path: &str) -> Option<PathBuf> {
    let path = Path::new(path);
    if !path.is_absolute() {
        return None;
    }
    let mut standardized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                standardized.pop();
            }
            other => standardized.push(other),
        }
    }
    Some(standardized)
}
