//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_scenario() -> Tool {
    Tool {
        name: "get_scenario".into(),
        title: "Get a Scenario or a Run".into(),
        description: "Validates a Scenario file (.trail, YAML) with line:column errors, reads a Run by runId or the one on a device, or returns the Scenario JSON Schema. Run one with run_scenario.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("fileName", schema::described_string("Name shown in diagnostics; defaults to the path's name.")),("operation", schema::constant_string("validate")),("path", schema::described_string("Path of a .trail file on this machine, at most 1 MiB.")),("source", schema::described_string("The Scenario text itself (YAML or JSON), instead of path."))], &["operation"]),schema::object(&[("deviceId", schema::string()),("operation", schema::constant_string("read")),("runId", schema::described_string("Without it, the device's Run."))], &["operation"]),schema::object(&[("operation", schema::constant_string("schema"))], &["operation"])]),
        annotations: support::read_only_annotations("Get a Scenario or a Run"),
        output_schema: Some(schema::root_any_of(vec![output_schema_schema(),output_schema_schema_2(),output_schema_schema_3(),schema::object(&[("schemaJSON", schema::string())], &["schemaJSON"])])),
        meta: None,
    }
}

pub(crate) fn run_scenario() -> Tool {
    Tool {
        name: "run_scenario".into(),
        title: "Run a Scenario".into(),
        description: "Runs a Scenario and returns step verdicts and evidence. erase_app steps erase app data; on a physical device, ask before passing confirm: true.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": schema::string(),"env": json!({"description": "Values of the Scenario's declared variables. Only these are sent: the MCP process environment is never read.","items": schema::object(&[("name", schema::string()),("value", schema::string())], &["name","value"]),"type": "array"}),"fileName": schema::described_string("Name shown in diagnostics; defaults to the path's name."),"operation": schema::constant_string("run"),"path": schema::described_string("Path of a .trail file on this machine, at most 1 MiB."),"source": schema::described_string("The Scenario text itself (YAML or JSON), instead of path."),"waitSeconds": schema::integer_range(Some(1), Some(1800))}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Run a Scenario", true, false),
        output_schema: Some(schema::root_any_of(vec![output_schema_schema(),output_schema_schema_2(),output_schema_schema_3(),schema::object(&[("schemaJSON", schema::string())], &["schemaJSON"])])),
        meta: None,
    }
}

pub(crate) fn cancel_scenario() -> Tool {
    Tool {
        name: "cancel_scenario".into(),
        title: "Cancel a Scenario Run".into(),
        description: "Cancels the Scenario Run on a device, whoever started it, or a Run by runId."
            .into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"properties": json!({"deviceId": schema::string(),"operation": schema::constant_string("cancel"),"runId": schema::described_string("Without it, the device's Run.")}),"required": [],"type": "object"}),
        ),
        annotations: support::mutating_annotations("Cancel a Scenario Run", false, true),
        output_schema: Some(schema::root_any_of(vec![
            output_schema_schema(),
            output_schema_schema_2(),
            output_schema_schema_3(),
            schema::object(&[("schemaJSON", schema::string())], &["schemaJSON"]),
        ])),
        meta: None,
    }
}

fn output_schema_schema() -> Value {
    schema::object(
        &[
            ("diagnostics", diagnostics_schema()),
            (
                "summary",
                schema::object(
                    &[
                        ("app", schema::string()),
                        ("erasesDataFor", schema::array(schema::string())),
                        ("name", schema::string()),
                        ("platform", schema::string()),
                        ("steps", schema::integer_range(Some(1), None)),
                        (
                            "variables",
                            schema::array(schema::object(
                                &[
                                    ("defaultValue", schema::string()),
                                    ("hasDefault", schema::boolean()),
                                    ("name", schema::string()),
                                    ("required", schema::boolean()),
                                    ("secret", schema::boolean()),
                                ],
                                &["name", "required", "secret"],
                            )),
                        ),
                    ],
                    &["name", "app", "steps", "variables"],
                ),
            ),
            ("valid", schema::boolean()),
        ],
        &["valid", "diagnostics"],
    )
}

fn diagnostics_schema() -> Value {
    schema::array(schema::object(
        &[
            ("code", schema::string()),
            ("column", schema::integer_range(Some(1), None)),
            ("line", schema::integer_range(Some(1), None)),
            ("message", schema::string()),
            ("path", schema::string()),
        ],
        &["line", "column", "path", "code", "message"],
    ))
}

fn output_schema_schema_2() -> Value {
    schema::object(
        &[("run", run_schema()), ("runDirectory", schema::string())],
        &["run", "runDirectory"],
    )
}

fn run_schema() -> Value {
    schema::object(
        &[
            ("app", schema::string()),
            (
                "device",
                schema::object(
                    &[
                        ("id", schema::string()),
                        ("name", schema::string()),
                        ("platform", schema::string()),
                    ],
                    &["id", "platform"],
                ),
            ),
            (
                "error",
                schema::object(
                    &[("code", schema::string()), ("message", schema::string())],
                    &["code", "message"],
                ),
            ),
            ("finishedAt", schema::string()),
            ("id", schema::string()),
            (
                "scenario",
                schema::object(
                    &[
                        ("fileName", schema::string()),
                        ("name", schema::string()),
                        ("sha256", schema::string()),
                    ],
                    &["name", "fileName", "sha256"],
                ),
            ),
            ("startedAt", schema::string()),
            (
                "startedBy",
                schema::object(
                    &[
                        ("clientKind", schema::string()),
                        ("clientName", schema::string()),
                    ],
                    &["clientKind"],
                ),
            ),
            (
                "steps",
                schema::array(schema::object(
                    &[
                        ("code", schema::string()),
                        ("column", schema::integer_range(Some(1), None)),
                        ("durationMilliseconds", schema::integer_range(Some(0), None)),
                        ("effectUncertain", schema::boolean()),
                        (
                            "evidence",
                            schema::object(
                                &[
                                    ("error", schema::string()),
                                    ("screenshot", schema::string()),
                                    ("snapshot", schema::string()),
                                ],
                                &[],
                            ),
                        ),
                        ("index", schema::integer_range(Some(0), None)),
                        ("line", schema::integer_range(Some(1), None)),
                        ("message", schema::string()),
                        (
                            "resolved",
                            schema::object(
                                &[
                                    (
                                        "frameInScreenPoints",
                                        schema::object(
                                            &[
                                                ("height", schema::number()),
                                                ("width", schema::number()),
                                                ("x", schema::number()),
                                                ("y", schema::number()),
                                            ],
                                            &["x", "y", "width", "height"],
                                        ),
                                    ),
                                    (
                                        "point",
                                        schema::object(
                                            &[("x", schema::number()), ("y", schema::number())],
                                            &["x", "y"],
                                        ),
                                    ),
                                ],
                                &[],
                            ),
                        ),
                        ("summary", schema::string()),
                        ("title", schema::string()),
                        ("tool", schema::string()),
                        (
                            "verdict",
                            schema::enumeration(&[
                                "pending", "running", "passed", "failed", "skipped",
                            ]),
                        ),
                    ],
                    &["index", "tool", "summary", "verdict"],
                )),
            ),
            (
                "verdict",
                schema::enumeration(&["running", "passed", "failed", "cancelled"]),
            ),
        ],
        &[
            "id",
            "scenario",
            "device",
            "app",
            "startedAt",
            "verdict",
            "steps",
        ],
    )
}

fn output_schema_schema_3() -> Value {
    schema::object(
        &[
            ("diagnostics", diagnostics_schema()),
            ("run", run_schema()),
            ("runDirectory", schema::string()),
        ],
        &["diagnostics"],
    )
}
