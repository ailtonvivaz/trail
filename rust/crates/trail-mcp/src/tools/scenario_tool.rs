//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::confirmation::CONFIRM_ARGUMENT;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::time::Instant;
use trail_client::{TrailScenarioEnvironment, TrailTextFile};
use trail_client_models::{
    TrailScenarioDiagnostic, TrailScenarioEvidence, TrailScenarioRunResult, TrailScenarioRunSelector,
};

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
        description: "Runs a Scenario and returns step verdicts and evidence. erase_app steps erase app data; on a physical device Trail asks the person first, so pass confirm: true only if they already agreed.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": schema::string(),"env": json!({"description": "Values of the Scenario's declared variables. Only these are sent: the MCP process environment is never read.","items": schema::object(&[("name", schema::string()),("value", schema::string())], &["name","value"]),"type": "array"}),"evidence": json!({"description": "What each step records. failure (default): the screen a passed step already read, and a fresh screenshot and snapshot of the failed step. all: a fresh screenshot and snapshot after every step, slower.","enum": ["failure","all"],"type": "string"}),"fileName": schema::described_string("Name shown in diagnostics; defaults to the path's name."),"operation": schema::constant_string("run"),"path": schema::described_string("Path of a .trail file on this machine, at most 1 MiB."),"source": schema::described_string("The Scenario text itself (YAML or JSON), instead of path."),"waitSeconds": schema::integer_range(Some(1), Some(1800))}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Run a Scenario", true, false),
        output_schema: Some(schema::root_any_of(vec![output_schema_schema(),output_schema_schema_2(),output_schema_schema_3(),schema::object(&[("schemaJSON", schema::string())], &["schemaJSON"])])),
        meta: None,
    }
}

pub(crate) fn cancel_scenario() -> Tool {
    Tool {
        name: "cancel_scenario".into(),
        title: "Cancel a Scenario Run".into(),
        description: "Cancels the Scenario Run on a device, whoever started it, or a Run by runId.".into(),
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
    schema::object(&[("run", run_schema()), ("runDirectory", schema::string())], &["run", "runDirectory"])
}

fn run_schema() -> Value {
    schema::object(
        &[
            ("app", schema::string()),
            (
                "device",
                schema::object(
                    &[("id", schema::string()), ("name", schema::string()), ("platform", schema::string())],
                    &["id", "platform"],
                ),
            ),
            (
                "error",
                schema::object(&[("code", schema::string()), ("message", schema::string())], &["code", "message"]),
            ),
            ("finishedAt", schema::string()),
            ("id", schema::string()),
            (
                "scenario",
                schema::object(
                    &[("fileName", schema::string()), ("name", schema::string()), ("sha256", schema::string())],
                    &["name", "fileName", "sha256"],
                ),
            ),
            ("startedAt", schema::string()),
            (
                "startedBy",
                schema::object(&[("clientKind", schema::string()), ("clientName", schema::string())], &["clientKind"]),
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
                        ("verdict", schema::enumeration(&["pending", "running", "passed", "failed", "skipped"])),
                    ],
                    &["index", "tool", "summary", "verdict"],
                )),
            ),
            ("verdict", schema::enumeration(&["running", "passed", "failed", "cancelled"])),
        ],
        &["id", "scenario", "device", "app", "startedAt", "verdict", "steps"],
    )
}

fn output_schema_schema_3() -> Value {
    schema::object(
        &[("diagnostics", diagnostics_schema()), ("run", run_schema()), ("runDirectory", schema::string())],
        &["diagnostics"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_scenario", ToolSplit::of(&["validate", "read", "schema"]), run);
    handlers.split_pinned("run_scenario", ToolSplit::of(&["run"]), pin_source, run);
    handlers.split("cancel_scenario", ToolSplit::of(&["cancel"]), run);
}

const DEFAULT_WAIT_SECONDS: i64 = 300;
const MAXIMUM_WAIT_SECONDS: i64 = 1800;

#[derive(Clone, Copy)]
enum Operation {
    Validate,
    Schema,
    Read,
    Run,
    Cancel,
}

#[derive(Deserialize)]
struct EnvironmentEntry {
    name: String,
    value: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    path: Option<String>,
    source: Option<String>,
    file_name: Option<String>,
    env: Option<Vec<EnvironmentEntry>>,
    run_id: Option<String>,
    wait_seconds: Option<i64>,
    evidence: Option<TrailScenarioEvidence>,
}

fn decoded(arguments: ToolArguments) -> Result<(Operation, Arguments), ToolFailure> {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("schema", Operation::Schema, &[]),
            ("validate", Operation::Validate, &["path", "source", "fileName"]),
            ("read", Operation::Read, &["runId", "deviceId"]),
            ("cancel", Operation::Cancel, &["runId", "deviceId"]),
            ("run", Operation::Run, &["deviceId", "path", "source", "fileName", "env", "waitSeconds", "evidence"]),
        ],
        "Scenario operation must be validate, schema, read, run or cancel.",
    )?;
    Ok((operation, decode(arguments, &keys)?))
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, arguments) = decoded(arguments)?;
    match operation {
        Operation::Schema => {
            let schema = context.client.scenario_schema().await?;
            answer(
                "The Scenario JSON Schema (draft 2020-12) is in `schemaJSON`.",
                &json!({ "schemaJSON": String::from_utf8_lossy(&schema) }),
            )
        }
        Operation::Validate => {
            let (source, file) = source_and_name(&arguments)?;
            let result = context.client.validate_scenario(&source, &file).await?;
            let text = if result.valid {
                let steps = result.summary.as_ref().map_or(0, |summary| summary.steps);
                format!("{file} is a valid Scenario ({steps} steps).{}", result.erasure_warning())
            } else {
                formatted(&result.diagnostics, &file)
            };
            answer(&text, &result.brief())
        }
        Operation::Read => {
            let result = context.client.read_scenario_run(&selector(&context, &arguments)?).await?;
            answer(&summary(&result), &result.brief())
        }
        Operation::Cancel => {
            let result = context.client.cancel_scenario_run(&selector(&context, &arguments)?).await?;
            answer(&summary(&result), &result.brief())
        }
        Operation::Run => start(context, arguments).await,
    }
}

async fn start(context: ToolContext, arguments: Arguments) -> ToolAnswer {
    let (source, file) = source_and_name(&arguments)?;
    let validation = context.client.validate_scenario(&source, &file).await?;
    let scenario = match &validation.summary {
        Some(scenario) if validation.valid => scenario,
        _ => return answer(&formatted(&validation.diagnostics, &file), &validation.brief()),
    };
    let device = context.device(arguments.device_id.as_deref())?;
    let explicit: BTreeMap<String, String> =
        arguments.env.unwrap_or_default().into_iter().map(|entry| (entry.name, entry.value)).collect();
    // The process's own environment stays out: the agent says every value it means to send.
    let values = TrailScenarioEnvironment::gather(&scenario.variables, &explicit, None, &BTreeMap::new())?;
    let started = context
        .client
        .start_scenario_run(&device, &source, &file, &values, arguments.evidence.unwrap_or_default())
        .await?;
    let Some(run) = &started.run else {
        return answer(&formatted(&started.diagnostics, &file), &started);
    };
    let wait = arguments.wait_seconds.unwrap_or(DEFAULT_WAIT_SECONDS).min(MAXIMUM_WAIT_SECONDS);
    let deadline = Instant::now() + Duration::from_secs(u64::try_from(wait).unwrap_or(0));
    let result = context.client.follow_scenario_run(&run.device.id, &run.id, Some(deadline), &|_| {}).await?;
    let mut text = summary(&result);
    if !result.run.is_finished() {
        text += &format!("\nStill running after {wait} s: read it with get_scenario operation=read runId={}.", run.id);
    }
    answer(&text, &result.brief())
}

fn formatted(diagnostics: &[TrailScenarioDiagnostic], file: &str) -> String {
    let lines: Vec<String> = diagnostics.iter().map(|diagnostic| diagnostic.formatted(file)).collect();
    lines.join("\n")
}

fn summary(result: &TrailScenarioRunResult) -> String {
    let run = &result.run;
    let device = run.device.name.as_ref().unwrap_or(&run.device.id);
    let mut lines = vec![format!("{} {} on {device} — run {}", run.verdict, run.scenario.name, run.id)];
    for step in run.steps.iter().filter(|step| step.verdict != "pending") {
        let title = step.title.as_ref().unwrap_or(&step.summary);
        let mut line = format!("{}. [{}] {title}", step.index + 1, step.verdict);
        if let Some(code) = &step.code {
            line += &format!(" — {code}: {}", step.message.as_deref().unwrap_or_default());
        }
        lines.push(line);
    }
    if let Some(error) = &run.error {
        lines.push(format!("{}: {}", error.code, error.message));
    }
    if let Some(directory) = &result.run_directory {
        lines.push(format!("Evidence: {directory}"));
    }
    lines.join("\n")
}

/// Reads the file once, before the person confirms anything: what they confirm is what runs, even when
/// the file changes meanwhile.
fn pin_source(mut arguments: ToolArguments) -> Result<ToolArguments, ToolFailure> {
    if !arguments.contains_key("path") {
        return Ok(arguments);
    }
    let mut input = arguments.clone();
    input.remove(CONFIRM_ARGUMENT);
    if input.get("operation").is_some_and(|operation| operation != "run") {
        return refuse("Expected a run operation.");
    }
    input.insert("operation".to_owned(), "run".into());
    let (source, file) = source_and_name(&decoded(input)?.1)?;
    arguments.remove("path");
    arguments.insert("fileName".to_owned(), file.into());
    arguments.insert("source".to_owned(), source.into());
    Ok(arguments)
}

fn source_and_name(arguments: &Arguments) -> Result<(String, String), ToolFailure> {
    match (&arguments.path, &arguments.source) {
        (Some(path), None) => {
            let file = resolved(path);
            let name = file.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
            Ok((read_scenario(&file, path)?, arguments.file_name.clone().unwrap_or(name)))
        }
        (None, Some(source)) => {
            Ok((source.clone(), arguments.file_name.clone().unwrap_or_else(|| "scenario.trail".to_owned())))
        }
        _ => refuse("Pass exactly one of path or source."),
    }
}

/// The file a path names: the home directory for `~`, and through symbolic links.
fn resolved(path: &str) -> PathBuf {
    let home = std::env::home_dir().filter(|_| path == "~" || path.starts_with("~/"));
    let file = match home {
        Some(home) => home.join(path.trim_start_matches('~').trim_start_matches('/')),
        None => PathBuf::from(path),
    };
    // A file that does not exist keeps its name: reading it says what is wrong.
    file.canonicalize().unwrap_or(file)
}

fn read_scenario(file: &Path, requested: &str) -> Result<String, ToolFailure> {
    if !file.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("trail")) {
        return refuse("path must be a .trail Scenario file; pass JSON text as source.");
    }
    TrailTextFile::read(file, requested).or_else(refuse)
}

fn selector(context: &ToolContext, arguments: &Arguments) -> Result<TrailScenarioRunSelector, ToolFailure> {
    match arguments.run_id.as_ref().filter(|id| !id.is_empty()) {
        Some(_) if arguments.device_id.is_some() => refuse("Pass runId or deviceId, not both."),
        Some(id) => Ok(TrailScenarioRunSelector::Run(id.clone())),
        None => Ok(TrailScenarioRunSelector::Device(context.device(arguments.device_id.as_deref())?)),
    }
}
