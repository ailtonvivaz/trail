//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn run_batch() -> Tool {
    Tool {
        name: "run_batch".into(),
        title: "Run a batch of steps".into(),
        description: "Runs up to 20 steps you already know in one call, each through its own tool; stops at the first failure. Answers a line per step and the screen after the last. A step is {\"<tool>\": {args}}, optional id, title, timeout (\"5s\"). Tools: tap, double_tap, long_press, swipe, type_text, fill, clear_text, press_key, press_button, go_back, go_home, scroll, wait_for_element, wait_for_settled, assert_element, launch_app, open_url, terminate_app, erase_app. query: @e3, a label or an object. ${NAME} reads TRAIL_VAR_NAME on this server. Act step by step when the next step depends on the screen.".into(),
        input_schema: schema::root_object(&[("deviceId", schema::described_string("Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("format", format_schema()),("steps", json!({"items": json!({"maxProperties": 4,"minProperties": 1,"properties": json!({"timeout": schema::string(),"title": schema::string()}),"type": "object"}),"maxItems": 20,"minItems": 1,"type": "array"}))], &["steps"]),
        annotations: support::mutating_annotations("Run a batch of steps", true, false),
        output_schema: Some(schema::root_object(&[("batchId", schema::string()),("screen", screen_schema()),("skipped", schema::integer_range(Some(1), None)),("steps", schema::array(schema::object(&[("code", schema::string()),("effectUncertain", schema::boolean()),("message", schema::string()),("note", schema::string()),("summary", schema::string()),("title", schema::string()),("verdict", schema::enumeration(&["pending","running","passed","failed","skipped"]))], &["summary","verdict"]))),("stoppedAt", schema::integer_range(Some(1), None)),("verdict", schema::enumeration(&["running","passed","failed","cancelled"]))], &["batchId","verdict","steps"])),
        meta: None,
    }
}

pub(crate) fn get_batch() -> Tool {
    Tool {
        name: "get_batch".into(),
        title: "Get a batch".into(),
        description: "Reads a run_batch from the last hour: the full answer of each step that ran. Without batchId, this server's last batch (also one you cancelled).".into(),
        input_schema: schema::root_object(&[("batchId", schema::described_string("From run_batch."))], &[]),
        annotations: support::read_only_annotations("Get a batch"),
        output_schema: Some(schema::root_object(&[("result", json!({"type": "object"})),("steps", schema::array(json!({"type": "object"})))], &["result","steps"])),
        meta: None,
    }
}

pub(crate) fn assert_element() -> Tool {
    Tool {
        name: "assert_element".into(),
        title: "Assert an element".into(),
        description: "Checks one element condition and answers passed: true or false (appears, disappears, actionable, or hasText with text), waiting up to timeoutMilliseconds. A screen that cannot be read is an error, not a failed assertion.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Defaults to the selected app in focus or the focused app.")),("deviceId", schema::described_string("Device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("format", format_schema()),("pollIntervalMilliseconds", schema::integer_range(Some(10), Some(5000))),("query", json!({"anyOf": [json!({"minLength": 1,"type": "string"}),json!({"additionalProperties": false,"anyOf": [json!({"required": ["value"]}),json!({"required": ["label"]}),json!({"required": ["accessibilityIdentifier"]}),json!({"required": ["role"]}),json!({"required": ["elementId"]})],"properties": json!({"accessibilityIdentifier": schema::string(),"elementId": schema::string(),"index": schema::integer_range(Some(0), None),"label": schema::string(),"role": role_schema(),"value": schema::string()}),"type": "object"})]})),("text", schema::described_string("Only with until=hasText.")),("timeoutMilliseconds", schema::integer_range(Some(1), Some(60000))),("until", schema::described_enumeration("appears: one target on screen. disappears: none on screen. actionable: on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.", &values::<ElementWaitUntil>()))], &["query","until"]),
        annotations: support::read_only_annotations("Assert an element"),
        output_schema: Some(schema::root_object(&[("element", schema::object(&[("state", schema::enumeration(&values::<ElementWaitState>()))], &["state"])),("passed", schema::boolean()),("screen", screen_schema())], &["passed"])),
        meta: None,
    }
}

fn format_schema() -> Value {
    schema::described_enumeration(
        "compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.",
        &values::<PerceptionFormat>(),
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
