//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
        description:
            "Presses at one screen point, holds, and drags to another (reordering, sliders).".into(),
        input_schema: schema::root_object(
            &[
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                (
                    "holdDurationMilliseconds",
                    schema::integer_range(Some(0), Some(10000)),
                ),
                (
                    "moveDurationMilliseconds",
                    schema::integer_range(Some(50), Some(10000)),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                (
                    "holdMilliseconds",
                    schema::integer_range(Some(0), Some(10000)),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
                (
                    "actionId",
                    schema::described_string(
                        "Optional canonical lowercase UUID used for action identity.",
                    ),
                ),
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
                        &[
                            ("clipped", schema::boolean()),
                            ("secure", schema::boolean()),
                            ("value", schema::string()),
                        ],
                        &[],
                    ),
                ),
                (
                    "matchedBy",
                    schema::enumeration(&values::<ElementMatchKind>()),
                ),
                ("outcome", schema::enumeration(&values::<InputOutcome>())),
                ("screen", screen_schema()),
                ("scrolled", scrolled_schema()),
                (
                    "terminal",
                    schema::enumeration(&values::<SynchronizationTerminal>()),
                ),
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
            (
                "mode",
                schema::enumeration(&["dispatch", "change", "settled"]),
            ),
            (
                "pollIntervalMilliseconds",
                schema::integer_range(Some(10), Some(5000)),
            ),
            (
                "quietWindowMilliseconds",
                schema::integer_range(Some(1), Some(10000)),
            ),
            (
                "signal",
                schema::enumeration(&values::<SynchronizationSignal>()),
            ),
            (
                "timeoutMilliseconds",
                schema::integer_range(Some(1), Some(60000)),
            ),
            (
                "visualDifferenceThresholdPermille",
                schema::integer_range(Some(1), Some(1000)),
            ),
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
        &[
            ("x", schema::number_range(Some(0.0), Some(1.0))),
            ("y", schema::number_range(Some(0.0), Some(1.0))),
        ],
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

fn scrolled_schema() -> Value {
    schema::object(
        &[
            (
                "direction",
                schema::enumeration(&values::<ScrollDirection>()),
            ),
            ("reachedEnd", schema::boolean()),
            ("swipes", schema::integer_range(Some(0), None)),
        ],
        &["swipes", "direction", "reachedEnd"],
    )
}
