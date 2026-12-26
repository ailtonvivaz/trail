//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode};
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::support::{QueryArguments, UntilArguments, text_queries};
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};
use trail_client::{TrailActionBatchStep, TrailActionBatchVariables, TrailClientErrorCode};
use trail_client_models::{
    ActionBatchBrief, ElementAssertionBrief, ElementWaitUntil, PerceptionFormat, TrailActionBatchResult,
    TrailActionBatchStepVerdict,
};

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

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}

pub(super) fn bind(handlers: &mut Handlers) {
    let last = LastBatch::default();
    let running = last.clone();
    handlers.tool("run_batch", move |context, arguments| run_steps(context, arguments, running.clone()));
    handlers.tool("get_batch", move |context, arguments| read(context, arguments, last.clone()));
    handlers.tool("assert_element", assert);
}

/// The batch this server ran last: what `get_batch` reads when the call names none.
#[derive(Clone, Default)]
struct LastBatch(Arc<Mutex<Option<String>>>);

impl LastBatch {
    fn id(&self) -> Option<String> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Names the batch about to run and answers the one it replaces.
    fn set(&self, id: &str) -> Option<String> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).replace(id.to_owned())
    }

    /// Puts `previous` back after the daemon refused `refused`, unless another batch began meanwhile.
    fn restore(&self, refused: &str, previous: Option<String>) {
        let mut last = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if last.as_deref() == Some(refused) {
            *last = previous;
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RunArguments {
    device_id: Option<String>,
    steps: Vec<Value>,
    format: Option<PerceptionFormat>,
}

async fn run_steps(context: ToolContext, arguments: ToolArguments, last: LastBatch) -> ToolAnswer {
    let arguments: RunArguments = decode(arguments, &["deviceId", "steps", "format"])?;
    let steps = arguments.steps.into_iter().map(step).collect::<Result<Vec<_>, _>>()?;
    let secrets = TrailActionBatchVariables::resolve(&steps, &BTreeMap::new(), &|name| (context.environment)(name))?;
    let device = context.device(arguments.device_id.as_deref())?;
    let batch = uuid::Uuid::new_v4().to_string();
    // Named before it runs: a cancelled batch can still be read.
    let previous = last.set(&batch);
    let result = match context.client.run_action_batch(&device, &steps, &secrets, &batch, true).await {
        Ok(result) => result,
        Err(error) => {
            if error.code == TrailClientErrorCode::InvalidArgument {
                last.restore(&batch, previous);
            }
            return Err(error.into());
        }
    };
    if let Some(synchronization) = &result.synchronization {
        context.observations.record_synchronization(synchronization, Some(&device));
    }
    let format = arguments.format.unwrap_or(PerceptionFormat::Compact);
    answer(&summary(&result), &ActionBatchBrief::new(&result, format))
}

/// A step as the agent wrote it: its tool's name with that tool's arguments.
fn step(value: Value) -> Result<TrailActionBatchStep, ToolFailure> {
    match value {
        Value::Object(step) => Ok(step.into_iter().collect()),
        _ => refuse(r#"Each step is an object such as {"tap": {"query": "@e3"}}."#),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReadArguments {
    batch_id: Option<String>,
}

async fn read(context: ToolContext, arguments: ToolArguments, last: LastBatch) -> ToolAnswer {
    let arguments: ReadArguments = decode(arguments, &["batchId"])?;
    let Some(batch) = arguments.batch_id.or_else(|| last.id()) else {
        return refuse("No batch ran on this server yet; pass batchId.");
    };
    let detail = context.client.read_action_batch(&batch).await?;
    answer(&summary(&detail.result), &detail)
}

fn summary(result: &TrailActionBatchResult) -> String {
    let mut lines = vec![format!("Batch {} ({})", result.verdict.as_str(), result.batch_id)];
    for step in &result.steps {
        if matches!(step.verdict, TrailActionBatchStepVerdict::Skipped | TrailActionBatchStepVerdict::Pending) {
            continue;
        }
        let title = step.title.as_ref().unwrap_or(&step.summary);
        let mut line = format!("{}. [{}] {title}", step.index + 1, step.verdict.as_str());
        if let Some(code) = &step.code {
            line += &format!(" — {code}");
        }
        lines.push(line);
    }
    lines.join("\n")
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AssertArguments {
    device_id: Option<String>,
    application_id: Option<String>,
    query: QueryArguments,
    until: ElementWaitUntil,
    text: Option<String>,
    timeout_milliseconds: Option<u64>,
    poll_interval_milliseconds: Option<u64>,
    format: Option<PerceptionFormat>,
}

const DEFAULT_ASSERTION_TIMEOUT_MILLISECONDS: u64 = 5_000;

async fn assert(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments = text_queries(arguments);
    if let Some(query @ Value::Object(_)) = arguments.get("query") {
        arguments::object(Some(query), "query", super::synchronization_tool::QUERY_KEYS)?;
    }
    let arguments: AssertArguments = decode(
        arguments,
        &[
            "deviceId",
            "applicationId",
            "query",
            "until",
            "text",
            "timeoutMilliseconds",
            "pollIntervalMilliseconds",
            "format",
        ],
    )?;
    let device = context.device(arguments.device_id.as_deref())?;
    let element = UntilArguments { query: arguments.query, until: Some(arguments.until), text: arguments.text };
    let assertion = context
        .client
        .assert_element(
            &device,
            arguments.application_id.as_deref(),
            &element.condition()?,
            arguments.timeout_milliseconds.unwrap_or(DEFAULT_ASSERTION_TIMEOUT_MILLISECONDS),
            arguments.poll_interval_milliseconds,
            true,
        )
        .await?;
    context.observations.record_synchronization(&assertion.synchronization, Some(&device));
    let verdict = if assertion.passed { "passed" } else { "failed" };
    let state = match &assertion.synchronization.element {
        Some(element) => format!(", state {}", element.state.as_str()),
        None => String::new(),
    };
    let format = arguments.format.unwrap_or(PerceptionFormat::Compact);
    answer(&format!("Assertion {verdict}{state}."), &ElementAssertionBrief::new(&assertion, format))
}
