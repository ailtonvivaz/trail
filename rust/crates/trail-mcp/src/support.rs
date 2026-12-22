//! What the tool definitions share: the device property and the hints.

use serde_json::{Map, Value};

use crate::schema;
use crate::tool::Annotations;

pub const DEVICE_ID_DESCRIPTION: &str = "ID, short reference, exact name or unique platform. Overrides the session default for this call.";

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
    text.strip_prefix("@e").is_some_and(|digits| {
        !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit())
    })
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
