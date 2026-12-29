use serde_json::{Map, Value, json};
use trail_base::DevicePlatform;
use trail_runtime::PerceptionRole;
use trail_tool_calls::{ToolCallDecoder, ToolCallObject, ToolCallValue};

use super::ScenarioStep;

/// The JSON Schema (2020-12) of a Scenario file, built from the tools a batch can call. Editors
/// read it through `# yaml-language-server: $schema=…`; it describes shape only — the parser and
/// the batch decoder stay the authority (variables, each argument's value, positions).
pub struct ScenarioSchema;

impl ScenarioSchema {
    pub const IDENTIFIER: &'static str = "urn:trail:schema:scenario";

    pub fn document() -> Value {
        let mut branches: Vec<Value> = ToolCallDecoder::tool_names().map(step).collect();
        branches.push(bare_step());
        json!({
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$id": Self::IDENTIFIER,
            "title": "Trail Scenario",
            "description": "A .trail file: steps run in order on one device, each a tool call as a batch sends it.",
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "app", "steps"],
            "properties": {
                "name": { "type": "string", "minLength": 1 },
                "description": { "type": "string" },
                "app": { "type": "string", "minLength": 1, "description": "Bundle id or package a step acts on when it names none." },
                "platform": enumeration(DevicePlatform::ALL.map(DevicePlatform::as_str)),
                "vars": {
                    "type": "object",
                    "propertyNames": { "pattern": "^[A-Z][A-Z0-9_]*$" },
                    "additionalProperties": {
                        "oneOf": [
                            { "type": "string" },
                            {
                                "type": "object",
                                "additionalProperties": false,
                                "properties": { "default": { "type": "string" }, "secret": { "type": "boolean" } },
                            },
                        ],
                    },
                },
                "steps": { "type": "array", "minItems": 1, "items": { "oneOf": branches } },
            },
            "$defs": {
                "query": {
                    "oneOf": [
                        { "type": "string", "minLength": 1, "description": "The element's text or label." },
                        {
                            "type": "object",
                            "additionalProperties": false,
                            "minProperties": 1,
                            "properties": {
                                "value": text(),
                                "label": text(),
                                "accessibilityIdentifier": text(),
                                "role": enumeration(ROLES.map(|role| role.as_str())),
                                "index": { "type": "integer", "minimum": 0 },
                            },
                        },
                    ],
                },
                "duration": {
                    "description": "A Scenario step waits up to 10s by default. Set timeout from 1ms to 300s. Batch steps allow up to 60s.",
                    "oneOf": [
                        { "type": "string", "pattern": "^[0-9]+(\\.[0-9]+)?(ms|s)$" },
                        { "type": "integer", "minimum": 1, "maximum": trail_runtime::synchronization_limits::SCENARIO_STEP_TIMEOUT_MAX_MS },
                    ],
                },
            },
        })
    }

    /// The document as pretty JSON with sorted keys.
    pub fn json() -> String {
        format!("{:#}", Self::document())
    }
}

const ROLES: [PerceptionRole; 25] = [
    PerceptionRole::Application,
    PerceptionRole::Window,
    PerceptionRole::Button,
    PerceptionRole::Text,
    PerceptionRole::TextField,
    PerceptionRole::SecureTextField,
    PerceptionRole::TextArea,
    PerceptionRole::Switch,
    PerceptionRole::Slider,
    PerceptionRole::Link,
    PerceptionRole::Image,
    PerceptionRole::List,
    PerceptionRole::ListItem,
    PerceptionRole::ScrollView,
    PerceptionRole::NavigationBar,
    PerceptionRole::TabBar,
    PerceptionRole::Tab,
    PerceptionRole::SearchField,
    PerceptionRole::Picker,
    PerceptionRole::ProgressIndicator,
    PerceptionRole::Keyboard,
    PerceptionRole::Key,
    PerceptionRole::Menu,
    PerceptionRole::MenuItem,
    PerceptionRole::Other,
];

fn text() -> Value {
    json!({ "type": "string", "minLength": 1 })
}

fn enumeration<const N: usize>(values: [&str; N]) -> Value {
    json!({ "type": "string", "enum": values.to_vec() })
}

/// An argument's shape where the schema can say it; the rest is the tool's own and the decoder
/// checks it.
fn argument(key: &str) -> Value {
    match key {
        "query" | "within" => json!({ "$ref": "#/$defs/query" }),
        "applicationId" | "url" | "text" | "key" | "button" => json!({ "type": "string" }),
        "title" | "body" => json!({ "type": "string" }),
        "data" => json!({ "type": "object", "additionalProperties": { "type": "string" } }),
        "relaunch" | "bestEffort" => json!({ "type": "boolean" }),
        "maxSwipes"
        | "fingers"
        | "durationMilliseconds"
        | "holdMilliseconds"
        | "timeoutMilliseconds"
        | "pollIntervalMilliseconds" => json!({ "type": "integer", "minimum": 0 }),
        _ => json!({}),
    }
}

/// `- go_home`: a tool whose arguments are all optional may be written as its name alone.
fn bare_step() -> Value {
    let tools: Vec<&str> = ToolCallDecoder::tool_names()
        .filter(|tool| {
            let step = ScenarioStep {
                tool: (*tool).to_owned(),
                title: None,
                summary: (*tool).to_owned(),
                position: None,
                call: ToolCallObject::from([((*tool).to_owned(), ToolCallValue::Object(ToolCallObject::new()))]),
                source: String::new(),
            };
            // A tool that needs an argument is not a step by its name alone.
            ToolCallDecoder::decode_scenario(&step.call_with_defaults("com.example.app"), 0, &Default::default())
                .is_ok()
        })
        .collect();
    json!({ "type": "string", "enum": tools })
}

fn step(tool: &str) -> Value {
    let keys = ToolCallDecoder::argument_keys(tool).unwrap_or_default();
    let arguments: Map<String, Value> = keys.into_iter().map(|key| (key.to_owned(), argument(key))).collect();
    let mut properties = Map::new();
    properties.insert(
        tool.to_owned(),
        json!({ "type": ["object", "null"], "additionalProperties": false, "properties": arguments }),
    );
    properties.insert("title".to_owned(), text());
    properties.insert("timeout".to_owned(), json!({ "$ref": "#/$defs/duration" }));
    json!({ "type": "object", "additionalProperties": false, "required": [tool], "properties": properties })
}
