//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn wait_for_screen_change() -> Tool {
    Tool {
        name: "wait_for_screen_change".into(),
        title: "Wait for screen change".into(),
        description: "Waits for the screen to change from what this server last showed you (a snapshot, an action or a scroll; read the screen first), for a change you did not cause such as a loading finishing. Answers terminal, changed and screen (lines; elements with format full).".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Defaults to the selected app in focus or the focused app.")),("deviceId", schema::described_string("Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("format", format_schema()),("pollIntervalMilliseconds", schema::integer_range(Some(10), Some(5000))),("signal", schema::enumeration(&values::<SynchronizationSignal>())),("timeoutMilliseconds", schema::integer_range(Some(1), Some(60000))),("visualDifferenceThresholdPermille", schema::integer_range(Some(1), Some(1000)))], &[]),
        annotations: Annotations { title: Some("Wait for screen change".into()), read_only_hint: true, destructive_hint: false, idempotent_hint: false, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("screen", screen_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["terminal","changed"])),
        meta: None,
    }
}

pub(crate) fn wait_for_settled() -> Tool {
    Tool {
        name: "wait_for_settled".into(),
        title: "Wait for screen to settle".into(),
        description: "Waits until the screen stays still for the quiet window (already still counts). Use it after an action that animates or loads.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Defaults to the selected app in focus or the focused app.")),("deviceId", schema::described_string("Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("format", format_schema()),("pollIntervalMilliseconds", schema::integer_range(Some(10), Some(5000))),("quietWindowMilliseconds", schema::integer_range(Some(1), Some(10000))),("signal", schema::enumeration(&values::<SynchronizationSignal>())),("timeoutMilliseconds", schema::integer_range(Some(1), Some(60000))),("visualDifferenceThresholdPermille", schema::integer_range(Some(1), Some(1000)))], &[]),
        annotations: Annotations { title: Some("Wait for screen to settle".into()), read_only_hint: true, destructive_hint: false, idempotent_hint: false, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("screen", screen_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["terminal","changed"])),
        meta: None,
    }
}

pub(crate) fn wait_for_element() -> Tool {
    Tool {
        name: "wait_for_element".into(),
        title: "Wait for element".into(),
        description: "Waits for one element: until appears, disappears, actionable or hasText (with text). Ends satisfied, timedOut (element.state says the last state seen: notFound, offscreen, disabled, moving, covered, textMismatch) or failed (target_ambiguous). Answers terminal, changed and screen.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Defaults to the selected app in focus or the focused app.")),("deviceId", schema::described_string("Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("format", format_schema()),("pollIntervalMilliseconds", schema::integer_range(Some(10), Some(5000))),("query", json!({"anyOf": [json!({"minLength": 1,"type": "string"}),json!({"additionalProperties": false,"anyOf": [json!({"required": ["value"]}),json!({"required": ["label"]}),json!({"required": ["accessibilityIdentifier"]}),json!({"required": ["role"]}),json!({"required": ["elementId"]})],"properties": json!({"accessibilityIdentifier": schema::string(),"elementId": schema::string(),"index": schema::integer_range(Some(0), None),"label": schema::string(),"role": role_schema(),"value": schema::string()}),"type": "object"})]})),("text", schema::described_string("Only with until=hasText.")),("timeoutMilliseconds", schema::integer_range(Some(1), Some(60000))),("until", schema::described_enumeration("appears: one target on screen. disappears: none on screen. actionable: on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.", &values::<ElementWaitUntil>()))], &["query","until"]),
        annotations: Annotations { title: Some("Wait for element".into()), read_only_hint: true, destructive_hint: false, idempotent_hint: false, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("screen", screen_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["terminal","changed"])),
        meta: None,
    }
}

fn format_schema() -> Value {
    schema::described_enumeration(
        "compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.",
        &values::<PerceptionFormat>(),
    )
}

fn element_schema() -> Value {
    schema::object(
        &[("state", schema::enumeration(&values::<ElementWaitState>()))],
        &["state"],
    )
}

fn screen_schema() -> Value {
    schema::object(
        &[
            ("app", schema::string()),
            (
                "elements",
                schema::bounded_array(common::agent_perception_element(), 128),
            ),
            ("keyboard", schema::boolean()),
            ("lines", schema::array(schema::string())),
            ("omitted", schema::integer_range(Some(1), None)),
            (
                "presence",
                schema::enumeration(&values::<ApplicationPresence>()),
            ),
            (
                "readiness",
                schema::enumeration(&values::<PerceptionReadiness>()),
            ),
            (
                "screenReader",
                schema::enumeration(&values::<ScreenReaderKind>()),
            ),
            ("truncated", schema::boolean()),
        ],
        &["app"],
    )
}

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}
