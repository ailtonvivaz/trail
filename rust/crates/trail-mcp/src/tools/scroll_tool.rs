//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn scroll() -> Tool {
    Tool {
        name: "scroll".into(),
        title: "Scroll".into(),
        description: "Scrolls the app until an element qualifies (until: an element query plus appears, actionable (default) or hasText), or one page without until. direction auto follows the target, or goes down and turns back once at the end; up, down, left, right say where the content advances. within names the container (default: the target's scrollable ancestor, else the largest on screen). Answers swipes, direction, reachedEnd, element.state when there is a target, and screen (lines; elements with format full). Failures say swipes and direction: target_not_found (reason end_of_list, max_swipes, text_mismatch), target_not_actionable (reason target_covered, target_not_hittable), target_ambiguous, scroll_container_not_found, timeout. Use this instead of swipe plus snapshot loops; to act on the element after, use tap (or another input tool) with scrollIntoView.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Scroll the selected app in focus or the focused app.")),("deviceId", support::device_id_schema()),("direction", schema::described_enumeration("Where the content advances: down reveals what is below. auto (default) follows the target.", &values::<ScrollDirection>())),("expectScreenReader", schema::enumeration(&["on","off"])),("format", schema::described_enumeration("compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.", &values::<PerceptionFormat>())),("maxSwipes", schema::integer_range(Some(1), Some(50))),("timeoutMs", schema::integer_range(Some(1), Some(60000))),("until", schema::object(&[("query", query_schema()),("text", schema::described_string("Only with until=hasText.")),("until", schema::described_enumeration("appears: on screen. actionable (default): on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.", &["appears","actionable","hasText"]))], &["query"])),("within", query_schema())], &[]),
        annotations: support::mutating_annotations("Scroll", false, false),
        output_schema: Some(schema::root_object(&[("direction", schema::enumeration(&values::<ScrollDirection>())),("element", schema::object(&[("state", schema::enumeration(&values::<ElementWaitState>()))], &["state"])),("reachedEnd", schema::boolean()),("screen", schema::object(&[("app", schema::string()),("elements", schema::bounded_array(common::agent_perception_element(), 128)),("keyboard", schema::boolean()),("lines", schema::array(schema::string())),("omitted", schema::integer_range(Some(1), None)),("presence", schema::enumeration(&values::<ApplicationPresence>())),("readiness", schema::enumeration(&values::<PerceptionReadiness>())),("screenReader", schema::enumeration(&values::<ScreenReaderKind>())),("truncated", schema::boolean())], &["app"])),("swipes", schema::integer_range(Some(0), None))], &["swipes","direction","reachedEnd"])),
        meta: None,
    }
}

fn query_schema() -> Value {
    json!({"anyOf": [json!({"minLength": 1,"type": "string"}),json!({"additionalProperties": false,"anyOf": [json!({"required": ["value"]}),json!({"required": ["label"]}),json!({"required": ["accessibilityIdentifier"]}),json!({"required": ["role"]}),json!({"required": ["elementId"]})],"properties": json!({"accessibilityIdentifier": schema::string(),"elementId": schema::string(),"index": schema::integer_range(Some(0), None),"label": schema::string(),"role": role_schema(),"value": schema::string()}),"type": "object"})]})
}

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}
