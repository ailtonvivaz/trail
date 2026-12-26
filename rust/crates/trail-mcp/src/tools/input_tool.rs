//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode};
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::support::{PolicyKnobs, QUERY_KEYS, QueryArguments, text_queries};
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse, required};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client::InputOptions;
use trail_client_models::{
    ActionBrief, ActionReceipt, ApplicationTarget, ElementInputAction, ElementMultiTouch, ElementQuery, HardwareButton,
    InputAction, InputCompletionPolicy, InputDefaults, InputDuration, InputKey, InputKeyModifier, MultiTouchGesture,
    NormalizedPoint, PerceptionCompactRenderer, PerceptionFormat, PhysicalInputAction, ScreenReaderExpectation,
    SynchronizationMode,
};

pub(crate) fn tap() -> Tool {
    Tool {
        name: "tap".into(),
        title: "Tap".into(),
        description: "Taps a screen point (point, normalized 0..1) or an element (query). Stop at the lock screen. fingers 2...5 taps with that many fingers side by side at once (a two-finger tap), around the point or the element's center. Answers changed, terminal and screen (lines; elements with format full).".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"oneOf": [json!({"required": ["point"]}),json!({"required": ["query"]})],"properties": json!({"actionId": schema::described_string("Optional canonical lowercase UUID used for action identity."),"application": application_schema(),"completion": completion_schema(),"deviceId": device_id_schema(),"expectScreenReader": schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"]),"fingers": json!({"description": "Fingers down together like a hand, 1...5 (default 1); with query, around the element's center.","maximum": 5,"minimum": 1,"type": "integer"}),"format": format_schema(),"point": point_schema(),"query": query_schema(),"scrollIntoView": schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")}),"type": "object"})),
        annotations: support::mutating_annotations("Tap", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn double_tap() -> Tool {
    Tool {
        name: "double_tap".into(),
        title: "Double tap".into(),
        description: "Double-taps a screen point (point) or an element (query).".into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"oneOf": [json!({"required": ["point"]}),json!({"required": ["query"]})],"properties": json!({"actionId": schema::described_string("Optional canonical lowercase UUID used for action identity."),"application": application_schema(),"completion": completion_schema(),"deviceId": device_id_schema(),"expectScreenReader": schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"]),"format": format_schema(),"point": point_schema(),"query": query_schema(),"scrollIntoView": schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")}),"type": "object"}),
        ),
        annotations: support::mutating_annotations("Double tap", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn long_press() -> Tool {
    Tool {
        name: "long_press".into(),
        title: "Long press".into(),
        description: "Presses and holds a screen point (point) or an element (query).".into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"oneOf": [json!({"required": ["point"]}),json!({"required": ["query"]})],"properties": json!({"actionId": schema::described_string("Optional canonical lowercase UUID used for action identity."),"application": application_schema(),"completion": completion_schema(),"deviceId": device_id_schema(),"durationMilliseconds": schema::integer_range(Some(250), Some(10000)),"expectScreenReader": schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"]),"format": format_schema(),"point": point_schema(),"query": query_schema(),"scrollIntoView": schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")}),"type": "object"}),
        ),
        annotations: support::mutating_annotations("Long press", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn swipe() -> Tool {
    Tool {
        name: "swipe".into(),
        title: "Swipe".into(),
        description: "Swipes from one screen point to another. fingers 2...5 swipes with that many fingers side by side (a three-finger swipe). To bring an element into view use scroll.".into(),
        input_schema: schema::root_object(&[("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),("completion", completion_schema()),("deviceId", device_id_schema()),("durationMilliseconds", schema::integer_range(Some(50), Some(10000))),("expectScreenReader", schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"])),("fingers", json!({"description": "Fingers moving together like a hand, 1...5 (default 1).","maximum": 5,"minimum": 1,"type": "integer"})),("format", format_schema()),("from", point_schema()),("to", point_schema())], &["from","to"]),
        annotations: support::mutating_annotations("Swipe", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn drag() -> Tool {
    Tool {
        name: "drag".into(),
        title: "Drag".into(),
        description: "Presses at one screen point, holds, and drags to another (reordering, sliders).".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
                ("from", point_schema()),
                ("holdDurationMilliseconds", schema::integer_range(Some(0), Some(10000))),
                ("moveDurationMilliseconds", schema::integer_range(Some(50), Some(10000))),
                ("to", point_schema()),
            ],
            &["from", "to"],
        ),
        annotations: support::mutating_annotations("Drag", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn pinch() -> Tool {
    Tool {
        name: "pinch".into(),
        title: "Pinch".into(),
        description: "Fingers around a point (point) or an element's center (query): pinch, spread or rotate, e.g. zoom a map or photo. scale above 1 spreads (zoom in), below 1 pinches (zoom out), within 0.1...10; degrees turns the fingers (positive clockwise, -720...720); both can combine, and at least one must change. Fingers that would leave the screen fail with invalid_argument: move the point or use a scale nearer 1. rotate_device is the device orientation.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"oneOf": [json!({"required": ["point"]}),json!({"required": ["query"]})],"properties": json!({"actionId": schema::described_string("Optional canonical lowercase UUID used for action identity."),"application": application_schema(),"completion": completion_schema(),"degrees": schema::number_range(Some(-720.0), Some(720.0)),"deviceId": device_id_schema(),"durationMilliseconds": schema::integer_range(Some(50), Some(10000)),"expectScreenReader": schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"]),"fingers": json!({"description": "Fingers of the hand that spreads, closes or turns, 2...5 (default 2).","maximum": 5,"minimum": 2,"type": "integer"}),"format": format_schema(),"point": point_schema(),"query": query_schema(),"scale": schema::number_range(Some(0.1), Some(10.0)),"scrollIntoView": schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")}),"type": "object"})),
        annotations: support::mutating_annotations("Pinch", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn type_text() -> Tool {
    Tool {
        name: "type_text".into(),
        title: "Type text".into(),
        description: "Types text, appending: into the focused field, or into the element named by query (it taps it first). Leave device credentials to the owner. To replace a value use fill.".into(),
        input_schema: schema::root_object(&[("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),("application", application_schema()),("completion", completion_schema()),("deviceId", device_id_schema()),("expectScreenReader", schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"])),("format", format_schema()),("query", query_schema()),("scrollIntoView", schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")),("text", schema::string())], &["text"]),
        annotations: support::mutating_annotations("Type text", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn fill() -> Tool {
    Tool {
        name: "fill".into(),
        title: "Fill field".into(),
        description: "Replaces a field's value (type_text appends). Checks nothing; with completion change or settled, field.value is the field as read.".into(),
        input_schema: schema::root_object(&[("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),("application", application_schema()),("completion", completion_schema()),("deviceId", device_id_schema()),("expectScreenReader", schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"])),("format", format_schema()),("query", query_schema()),("scrollIntoView", schema::described_boolean("With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.")),("text", schema::string())], &["query","text"]),
        annotations: support::mutating_annotations("Fill field", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn clear_text() -> Tool {
    Tool {
        name: "clear_text".into(),
        title: "Clear field".into(),
        description: "Empties a field (a fill with no text).".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("application", application_schema()),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
                ("query", query_schema()),
                (
                    "scrollIntoView",
                    schema::described_boolean(
                        "With query: first scroll until the element is actionable (like scroll with direction auto), then act. Default false.",
                    ),
                ),
            ],
            &["query"],
        ),
        annotations: support::mutating_annotations("Clear field", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn press_key() -> Tool {
    Tool {
        name: "press_key".into(),
        title: "Press key".into(),
        description: "Presses a keyboard key on the device, optionally with modifiers held (Shift+Enter: key return, modifiers [shift]). A device that cannot press a modifier refuses with input_unsupported.".into(),
        input_schema: schema::root_object(&[("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),("completion", completion_schema()),("deviceId", device_id_schema()),("expectScreenReader", schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"])),("format", format_schema()),("key", schema::enumeration(&values::<InputKey>())),("modifiers", json!({"description": "Modifiers held around the key. Omit for the bare key.","items": schema::enumeration(&values::<InputKeyModifier>()),"maxItems": 4,"type": "array"}))], &["key"]),
        annotations: support::mutating_annotations("Press key", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn press_button() -> Tool {
    Tool {
        name: "press_button".into(),
        title: "Press hardware button".into(),
        description: "Presses a hardware button the device has, optionally holding it.".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("button", schema::enumeration(&values::<HardwareButton>())),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
                ("holdMilliseconds", schema::integer_range(Some(0), Some(10000))),
            ],
            &["button"],
        ),
        annotations: support::mutating_annotations("Press hardware button", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn go_home() -> Tool {
    Tool {
        name: "go_home".into(),
        title: "Go home".into(),
        description: "Goes to the home screen.".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
            ],
            &[],
        ),
        annotations: support::mutating_annotations("Go home", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn go_back() -> Tool {
    Tool {
        name: "go_back".into(),
        title: "Go back".into(),
        description: "Presses Android Back. iOS has no system Back (input_unsupported) unless bestEffort is true: it swipes in from the left edge and fails when the screen did not change.".into(),
        input_schema: schema::root_object(&[("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),("bestEffort", schema::boolean()),("completion", completion_schema()),("deviceId", device_id_schema()),("expectScreenReader", schema::described_enumeration("Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.", &["on","off"])),("format", format_schema())], &[]),
        annotations: support::mutating_annotations("Go back", false, false),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("element", element_schema()),("failureCode", schema::string()),("field", schema::object(&[("clipped", schema::boolean()),("secure", schema::boolean()),("value", schema::string())], &[])),("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),("outcome", schema::enumeration(&values::<InputOutcome>())),("screen", screen_schema()),("scrolled", scrolled_schema()),("terminal", schema::enumeration(&values::<SynchronizationTerminal>()))], &["outcome"])),
        meta: None,
    }
}

pub(crate) fn open_app_switcher() -> Tool {
    Tool {
        name: "open_app_switcher".into(),
        title: "Open app switcher".into(),
        description: "Opens the app switcher.".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
            ],
            &[],
        ),
        annotations: support::mutating_annotations("Open app switcher", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

pub(crate) fn shake() -> Tool {
    Tool {
        name: "shake".into(),
        title: "Shake".into(),
        description: "Shakes the device.".into(),
        input_schema: schema::root_object(
            &[
                ("actionId", schema::described_string("Optional canonical lowercase UUID used for action identity.")),
                ("completion", completion_schema()),
                ("deviceId", device_id_schema()),
                (
                    "expectScreenReader",
                    schema::described_enumeration(
                        "Fail with screen_reader_state_mismatch, nothing run, unless the reader is on/off.",
                        &["on", "off"],
                    ),
                ),
                ("format", format_schema()),
            ],
            &[],
        ),
        annotations: support::mutating_annotations("Shake", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("element", element_schema()),
                ("failureCode", schema::string()),
                (
                    "field",
                    schema::object(
                        &[("clipped", schema::boolean()), ("secure", schema::boolean()), ("value", schema::string())],
                        &[],
                    ),
                ),
                ("matchedBy", schema::enumeration(&values::<ElementMatchKind>())),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                ("terminal", schema::enumeration(&values::<SynchronizationTerminal>())),
            ],
            &["outcome"],
        )),
        meta: None,
    }
}

fn application_schema() -> Value {
    json!({"oneOf": [schema::object(&[("kind", schema::constant_string("foreground"))], &["kind"]),schema::object(&[("identifier", schema::string()),("kind", schema::constant_string("identifier"))], &["kind","identifier"])]})
}

fn completion_schema() -> Value {
    schema::object(
        &[
            ("applicationId", schema::string()),
            ("mode", schema::enumeration(&["dispatch", "change", "settled"])),
            ("pollIntervalMilliseconds", schema::integer_range(Some(10), Some(5000))),
            ("quietWindowMilliseconds", schema::integer_range(Some(1), Some(10000))),
            ("signal", schema::enumeration(&values::<SynchronizationSignal>())),
            ("timeoutMilliseconds", schema::integer_range(Some(1), Some(60000))),
            ("visualDifferenceThresholdPermille", schema::integer_range(Some(1), Some(1000))),
        ],
        &["mode"],
    )
}

fn device_id_schema() -> Value {
    schema::described_string(
        "Optional device selector: ID, short reference, exact name or unique platform. Falls back to TRAIL_DEVICE or automatic selection.",
    )
}

fn format_schema() -> Value {
    schema::described_enumeration(
        "compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.",
        &values::<PerceptionFormat>(),
    )
}

fn point_schema() -> Value {
    schema::object(
        &[("x", schema::number_range(Some(0.0), Some(1.0))), ("y", schema::number_range(Some(0.0), Some(1.0)))],
        &["x", "y"],
    )
}

fn query_schema() -> Value {
    json!({"anyOf": [json!({"minLength": 1,"type": "string"}),json!({"additionalProperties": false,"anyOf": [json!({"required": ["value"]}),json!({"required": ["label"]}),json!({"required": ["accessibilityIdentifier"]}),json!({"required": ["role"]}),json!({"required": ["elementId"]})],"properties": json!({"accessibilityIdentifier": schema::string(),"elementId": schema::string(),"index": schema::integer_range(Some(0), None),"label": schema::string(),"role": role_schema(),"value": schema::string()}),"type": "object"})]})
}

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}

fn element_schema() -> Value {
    schema::object(&[("state", schema::enumeration(&values::<ElementWaitState>()))], &["state"])
}

fn screen_schema() -> Value {
    schema::object(
        &[
            ("app", schema::string()),
            ("elements", schema::bounded_array(common::agent_perception_element(), 128)),
            ("keyboard", schema::boolean()),
            ("lines", schema::array(schema::string())),
            ("omitted", schema::integer_range(Some(1), None)),
            ("presence", schema::enumeration(&values::<ApplicationPresence>())),
            ("readiness", schema::enumeration(&values::<PerceptionReadiness>())),
            ("screenReader", schema::enumeration(&values::<ScreenReaderKind>())),
            ("truncated", schema::boolean()),
        ],
        &["app"],
    )
}

fn scrolled_schema() -> Value {
    schema::object(
        &[
            ("direction", schema::enumeration(&values::<ScrollDirection>())),
            ("reachedEnd", schema::boolean()),
            ("swipes", schema::integer_range(Some(0), None)),
        ],
        &["swipes", "direction", "reachedEnd"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    for verb in VERBS {
        handlers.tool(verb.name, move |context, arguments| run(context, arguments, verb));
    }
}

#[derive(Clone, Copy)]
enum Kind {
    Tap,
    DoubleTap,
    LongPress,
    Swipe,
    Drag,
    Pinch,
    Type,
    Fill,
    Clear,
    PressKey,
    PressButton,
    Home,
    Back,
    AppSwitcher,
    Shake,
}

/// What a verb aims at.
#[derive(Clone, Copy)]
enum Scope {
    /// A point or an element, exactly one.
    Either,
    Physical,
    Element,
    /// An element, or whatever has the focus.
    ElementOptional,
}

/// One tool: the action it performs and the arguments that describe it.
struct Verb {
    name: &'static str,
    kind: Kind,
    scope: Scope,
    keys: &'static [&'static str],
}

const fn verb(name: &'static str, kind: Kind, scope: Scope, keys: &'static [&'static str]) -> Verb {
    Verb { name, kind, scope, keys }
}

static VERBS: &[Verb] = &[
    verb("tap", Kind::Tap, Scope::Either, &["point", "application", "query", "fingers"]),
    verb("double_tap", Kind::DoubleTap, Scope::Either, &["point", "application", "query"]),
    verb("long_press", Kind::LongPress, Scope::Either, &["point", "application", "query", "durationMilliseconds"]),
    verb("swipe", Kind::Swipe, Scope::Physical, &["from", "to", "durationMilliseconds", "fingers"]),
    verb("drag", Kind::Drag, Scope::Physical, &["from", "to", "holdDurationMilliseconds", "moveDurationMilliseconds"]),
    verb(
        "pinch",
        Kind::Pinch,
        Scope::Either,
        &["point", "application", "query", "scale", "degrees", "fingers", "durationMilliseconds"],
    ),
    verb("type_text", Kind::Type, Scope::ElementOptional, &["application", "query", "text"]),
    verb("fill", Kind::Fill, Scope::Element, &["application", "query", "text"]),
    verb("clear_text", Kind::Clear, Scope::Element, &["application", "query"]),
    verb("press_key", Kind::PressKey, Scope::Physical, &["key", "modifiers"]),
    verb("press_button", Kind::PressButton, Scope::Physical, &["button", "holdMilliseconds"]),
    verb("go_home", Kind::Home, Scope::Physical, &[]),
    verb("go_back", Kind::Back, Scope::Physical, &["bestEffort"]),
    verb("open_app_switcher", Kind::AppSwitcher, Scope::Physical, &[]),
    verb("shake", Kind::Shake, Scope::Physical, &[]),
];

/// The arguments every verb takes.
const SHARED_KEYS: &[&str] = &["deviceId", "actionId", "completion", "format", "scrollIntoView", "expectScreenReader"];

const COMPLETION_KEYS: &[&str] = &[
    "mode",
    "signal",
    "applicationId",
    "timeoutMilliseconds",
    "pollIntervalMilliseconds",
    "quietWindowMilliseconds",
    "visualDifferenceThresholdPermille",
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SharedArguments {
    device_id: Option<String>,
    action_id: Option<String>,
    completion: Option<CompletionArguments>,
    format: Option<PerceptionFormat>,
    scroll_into_view: Option<bool>,
    expect_screen_reader: Option<ScreenReaderExpectation>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompletionArguments {
    mode: SynchronizationMode,
    application_id: Option<String>,
    #[serde(flatten)]
    knobs: PolicyKnobs,
}

/// Read apart from the point itself, whose limits have a message of their own.
#[derive(Deserialize)]
struct PointArguments {
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum ApplicationKind {
    Foreground,
    Identifier,
}

#[derive(Deserialize)]
struct ApplicationArguments {
    kind: ApplicationKind,
    identifier: Option<String>,
}

impl ApplicationArguments {
    fn target(self) -> Result<ApplicationTarget, ToolFailure> {
        match (self.kind, self.identifier) {
            (ApplicationKind::Foreground, None) => Ok(ApplicationTarget::Foreground),
            (ApplicationKind::Foreground, Some(_)) => {
                refuse("Foreground application target cannot include an identifier.")
            }
            (ApplicationKind::Identifier, Some(identifier)) => Ok(ApplicationTarget::identifier(identifier)?),
            (ApplicationKind::Identifier, None) => refuse("Identifier application target requires an identifier."),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ActionArguments {
    application: Option<ApplicationArguments>,
    query: Option<QueryArguments>,
    point: Option<PointArguments>,
    from: Option<PointArguments>,
    to: Option<PointArguments>,
    duration_milliseconds: Option<u64>,
    hold_duration_milliseconds: Option<u64>,
    move_duration_milliseconds: Option<u64>,
    text: Option<String>,
    key: Option<InputKey>,
    modifiers: Option<Vec<InputKeyModifier>>,
    best_effort: Option<bool>,
    button: Option<HardwareButton>,
    hold_milliseconds: Option<u64>,
    scale: Option<f64>,
    degrees: Option<f64>,
    fingers: Option<i64>,
}

async fn run(context: ToolContext, arguments: ToolArguments, verb: &'static Verb) -> ToolAnswer {
    let (shared, action, on_element) = split(text_queries(arguments), verb)?;
    arguments::reject_unknown_keys(&shared, SHARED_KEYS, None)?;
    check_action(&action)?;
    if let Some(completion) = shared.get("completion") {
        arguments::object(Some(completion), "completion", COMPLETION_KEYS)?;
    }
    let shared: SharedArguments = decode(shared, SHARED_KEYS)?;
    let action: ActionArguments = decode(action, verb.keys)?;
    let action = if on_element {
        InputAction::Element(action.on_element(verb.kind)?)
    } else {
        InputAction::Physical(action.on_screen(verb.kind)?)
    };
    let completion = match shared.completion {
        Some(completion) => completion.knobs.policy(completion.mode, completion.application_id)?,
        None => InputCompletionPolicy::dispatch(),
    };
    let device = context.device(shared.device_id.as_deref())?;
    let options = InputOptions {
        action_id: shared.action_id,
        completion,
        scroll_into_view: shared.scroll_into_view.unwrap_or(false),
        expect_screen_reader: shared.expect_screen_reader.map(Into::into),
        agent_evidence: true,
    };
    let receipt = context.client.perform_agent_input(&device, &action, options).await?;
    if let Some(synchronization) = &receipt.synchronization {
        context.observations.record_synchronization(synchronization, Some(&device));
    }
    let format = shared.format.unwrap_or(PerceptionFormat::Compact);
    answer(&summary(&receipt), &ActionBrief::new(&receipt, format))
}

/// The shared arguments, the ones of the action, and whether it aims at an element.
fn split(mut shared: ToolArguments, verb: &Verb) -> Result<(ToolArguments, ToolArguments, bool), ToolFailure> {
    let mut action = ToolArguments::new();
    for key in verb.keys {
        if let Some(value) = shared.remove(*key) {
            action.insert((*key).to_owned(), value);
        }
    }
    let on_element = match verb.scope {
        Scope::Physical => false,
        Scope::Element => true,
        Scope::Either if action.contains_key("point") == action.contains_key("query") => {
            return refuse(format!("{} takes either point or query.", verb.name));
        }
        Scope::Either | Scope::ElementOptional => action.contains_key("query"),
    };
    if !on_element && action.contains_key("application") {
        return refuse("application goes with query.");
    }
    Ok((shared, action, on_element))
}

fn check_action(action: &ToolArguments) -> Result<(), ToolFailure> {
    let nested: [(&str, &[&str]); 5] = [
        ("point", &["x", "y"]),
        ("from", &["x", "y"]),
        ("to", &["x", "y"]),
        ("application", &["kind", "identifier"]),
        ("query", QUERY_KEYS),
    ];
    for (field, keys) in nested {
        if let Some(value) = action.get(field) {
            arguments::object(Some(value), &format!("action.{field}"), keys)?;
        }
    }
    Ok(())
}

fn point(value: Option<PointArguments>, field: &str) -> Result<NormalizedPoint, ToolFailure> {
    let PointArguments { x, y } = required(value, field)?;
    Ok(NormalizedPoint::new(x, y)?)
}

fn duration(value: Option<u64>, default: u64) -> Result<InputDuration, ToolFailure> {
    Ok(InputDuration::new(value.unwrap_or(default))?)
}

impl ActionArguments {
    /// How many fingers beyond a plain touch, when there are any.
    fn several_fingers(&self) -> Result<Option<i64>, ToolFailure> {
        let maximum = MultiTouchGesture::MAXIMUM_FINGERS;
        match self.fingers {
            Some(fingers) if !(1..=maximum).contains(&fingers) => {
                refuse(format!("fingers must be within 1...{maximum}."))
            }
            fingers => Ok(fingers.filter(|fingers| *fingers >= 2)),
        }
    }

    fn on_screen(self, kind: Kind) -> Result<PhysicalInputAction, ToolFailure> {
        Ok(match kind {
            Kind::Tap => {
                let fingers = self.several_fingers();
                let point = point(self.point, "action.point")?;
                match fingers? {
                    Some(fingers) => PhysicalInputAction::MultiTouch(MultiTouchGesture::Tap { point, fingers }),
                    None => PhysicalInputAction::Tap { point },
                }
            }
            Kind::DoubleTap => PhysicalInputAction::DoubleTap { point: point(self.point, "action.point")? },
            Kind::LongPress => PhysicalInputAction::LongPress {
                point: point(self.point, "action.point")?,
                duration: duration(self.duration_milliseconds, InputDefaults::LONG_PRESS_MILLISECONDS)?,
            },
            Kind::Swipe => {
                let fingers = self.several_fingers();
                let from = point(self.from, "action.from")?;
                let to = point(self.to, "action.to")?;
                let duration = duration(self.duration_milliseconds, InputDefaults::SWIPE_MILLISECONDS)?;
                match fingers? {
                    Some(fingers) => {
                        PhysicalInputAction::MultiTouch(MultiTouchGesture::Swipe { from, to, fingers, duration })
                    }
                    None => PhysicalInputAction::Swipe { from, to, duration },
                }
            }
            Kind::Pinch => PhysicalInputAction::MultiTouch(MultiTouchGesture::Pinch {
                center: point(self.point, "action.point")?,
                scale: self.scale.unwrap_or(1.0),
                degrees: self.degrees.unwrap_or(0.0),
                fingers: self.fingers.unwrap_or(2),
                duration: duration(self.duration_milliseconds, InputDefaults::SWIPE_MILLISECONDS)?,
            }),
            Kind::Drag => PhysicalInputAction::Drag {
                from: point(self.from, "action.from")?,
                to: point(self.to, "action.to")?,
                hold_duration: duration(self.hold_duration_milliseconds, InputDefaults::DRAG_HOLD_MILLISECONDS)?,
                move_duration: duration(self.move_duration_milliseconds, InputDefaults::DRAG_MOVE_MILLISECONDS)?,
            },
            Kind::Type => PhysicalInputAction::TypeFocused { text: required(self.text, "action.text")? },
            Kind::PressKey => PhysicalInputAction::PressKey {
                key: required(self.key, "action.key")?,
                modifiers: self.modifiers.unwrap_or_default().into_iter().collect(),
            },
            Kind::PressButton => PhysicalInputAction::PressButton {
                button: required(self.button, "action.button")?,
                hold: duration(self.hold_milliseconds, InputDefaults::BUTTON_HOLD_MILLISECONDS)?,
            },
            Kind::Home => PhysicalInputAction::Home,
            Kind::Back => PhysicalInputAction::Back { best_effort: self.best_effort.unwrap_or(false) },
            Kind::AppSwitcher => PhysicalInputAction::AppSwitcher,
            Kind::Shake => PhysicalInputAction::Shake,
            Kind::Fill | Kind::Clear => return refuse(UNSUPPORTED),
        })
    }

    fn on_element(self, kind: Kind) -> Result<ElementInputAction, ToolFailure> {
        // A wrong number of fingers is said before anything about the element.
        let fingers = if matches!(kind, Kind::Tap) { self.several_fingers()? } else { None };
        let application = match self.application {
            Some(application) => application.target()?,
            None => ApplicationTarget::Foreground,
        };
        let query: ElementQuery = required(self.query, "action.query")?.query()?;
        Ok(match kind {
            Kind::Tap => match fingers {
                Some(fingers) => {
                    ElementInputAction::MultiTouch { application, query, gesture: ElementMultiTouch::Tap { fingers } }
                }
                None => ElementInputAction::Tap { application, query },
            },
            Kind::Pinch => ElementInputAction::MultiTouch {
                application,
                query,
                gesture: ElementMultiTouch::Pinch {
                    scale: self.scale.unwrap_or(1.0),
                    degrees: self.degrees.unwrap_or(0.0),
                    fingers: self.fingers.unwrap_or(2),
                    duration: duration(self.duration_milliseconds, InputDefaults::SWIPE_MILLISECONDS)?,
                },
            },
            Kind::DoubleTap => ElementInputAction::DoubleTap { application, query },
            Kind::LongPress => ElementInputAction::LongPress {
                application,
                query,
                duration: duration(self.duration_milliseconds, InputDefaults::LONG_PRESS_MILLISECONDS)?,
            },
            Kind::Type => ElementInputAction::Type { application, query, text: required(self.text, "action.text")? },
            Kind::Fill => ElementInputAction::Fill { application, query, text: self.text.unwrap_or_default() },
            Kind::Clear => ElementInputAction::Fill { application, query, text: String::new() },
            Kind::Swipe
            | Kind::Drag
            | Kind::PressKey
            | Kind::PressButton
            | Kind::Home
            | Kind::Back
            | Kind::AppSwitcher
            | Kind::Shake => return refuse(UNSUPPORTED),
        })
    }
}

const UNSUPPORTED: &str = "Unsupported input scope and kind combination.";

fn summary(receipt: &ActionReceipt) -> String {
    let mut text = format!("{} {}", receipt.kind.as_str(), receipt.outcome.as_str());
    if let Some(synchronization) = &receipt.synchronization {
        text.push_str(", ");
        text.push_str(synchronization.terminal.as_str());
        if let Some(snapshot) = &synchronization.terminal_snapshot {
            text.push_str(" · ");
            text.push_str(&PerceptionCompactRenderer::summary(snapshot));
        }
    }
    let notice =
        receipt.screen_reader.as_ref().and_then(|reader| reader.touch_bypass_notice("perform_screen_reader_action"));
    if let Some(notice) = notice {
        text.push('\n');
        text.push_str(&notice);
    }
    text
}
