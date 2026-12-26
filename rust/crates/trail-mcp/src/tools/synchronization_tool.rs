//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, TrailMcpArgumentError, decode, reject_unknown_keys};
use crate::common;
use crate::schema;
use crate::support::{PolicyKnobs, QueryArguments, UntilArguments, text_queries};
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client_models::{
    ElementWaitUntil, PerceptionFormat, SynchronizationBrief, SynchronizationMode, SynchronizationWaitResult,
};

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

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("wait_for_screen_change", |context, arguments| run(context, arguments, &CHANGE));
    handlers.tool("wait_for_settled", |context, arguments| run(context, arguments, &SETTLED));
    handlers.tool("wait_for_element", |context, arguments| run(context, arguments, &ELEMENT));
}

/// How these tools name an element.
pub(super) const QUERY_KEYS: &[&str] = &["value", "accessibilityIdentifier", "role", "index", "elementId"];

struct Wait {
    mode: SynchronizationMode,
    keys: &'static [&'static str],
}

static CHANGE: Wait = Wait {
    mode: SynchronizationMode::Change,
    keys: &[
        "deviceId",
        "applicationId",
        "format",
        "signal",
        "timeoutMilliseconds",
        "pollIntervalMilliseconds",
        "visualDifferenceThresholdPermille",
    ],
};

static SETTLED: Wait = Wait {
    mode: SynchronizationMode::Settled,
    keys: &[
        "deviceId",
        "applicationId",
        "format",
        "signal",
        "timeoutMilliseconds",
        "pollIntervalMilliseconds",
        "quietWindowMilliseconds",
        "visualDifferenceThresholdPermille",
    ],
};

static ELEMENT: Wait = Wait {
    mode: SynchronizationMode::Element,
    keys: &[
        "deviceId",
        "applicationId",
        "format",
        "timeoutMilliseconds",
        "pollIntervalMilliseconds",
        "query",
        "until",
        "text",
    ],
};

const NO_OBSERVATION: &str = "No screen to wait from yet. Read the screen with snapshot (or act with an input tool such as tap) first, then wait for a change; or use wait_for_settled to wait for the screen to stop moving.";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    format: Option<PerceptionFormat>,
    #[serde(flatten)]
    knobs: PolicyKnobs,
    query: Option<QueryArguments>,
    until: Option<ElementWaitUntil>,
    text: Option<String>,
}

async fn run(context: ToolContext, arguments: ToolArguments, wait: &'static Wait) -> ToolAnswer {
    let arguments = text_queries(arguments);
    reject_unknown_keys(&arguments, wait.keys, None)?;
    let names_element = ["query", "until", "text"].iter().any(|key| arguments.contains_key(*key));
    if names_element {
        arguments::object(arguments.get("query"), "element.query", QUERY_KEYS)?;
    }
    let arguments: Arguments = decode(arguments, wait.keys)?;
    if names_element && arguments.until.is_none() {
        return Err(TrailMcpArgumentError::invalid().into());
    }
    let policy = arguments.knobs.policy(wait.mode, arguments.application_id.clone())?;
    let device = context.device(arguments.device_id.as_deref())?;
    let application = arguments.application_id.as_deref();
    let format = arguments.format.unwrap_or(PerceptionFormat::Compact);
    if wait.mode == SynchronizationMode::Element {
        let Some(query) = arguments.query else {
            return refuse("element goes with policy.mode=element, and element mode needs element.");
        };
        let element = UntilArguments { query, until: arguments.until, text: arguments.text };
        let result = context
            .client
            .wait_for_agent_element(
                &device,
                application,
                element.condition()?,
                policy.timeout_milliseconds,
                policy.poll_interval_milliseconds,
            )
            .await?;
        let state = match &result.synchronization.element {
            Some(element) => format!(", state {}", element.state.as_str()),
            None => String::new(),
        };
        let terminal = result.synchronization.terminal.as_str();
        return told(
            &context,
            &device,
            &format!("Element wait finished with terminal {terminal}{state}."),
            &result,
            format,
        );
    }
    let baseline = if wait.mode == SynchronizationMode::Change {
        let Some(observation) = context.observations.last_observation(&device, application) else {
            return refuse(NO_OBSERVATION);
        };
        Some(observation)
    } else {
        None
    };
    let result = context
        .client
        .wait_for_agent_synchronization(
            &device,
            application,
            &policy,
            baseline.as_ref().map(|baseline| &baseline.semantic),
            baseline.as_ref().and_then(|baseline| baseline.visual.as_ref()),
        )
        .await?;
    let terminal = result.synchronization.terminal.as_str();
    let text = format!("Synchronization wait finished with terminal {terminal}.");
    told(&context, &device, &text, &result, format)
}

fn told(
    context: &ToolContext,
    device: &str,
    text: &str,
    result: &SynchronizationWaitResult,
    format: PerceptionFormat,
) -> ToolAnswer {
    context.observations.record_synchronization(&result.synchronization, Some(device));
    answer(text, &SynchronizationBrief::new(&result.synchronization, format))
}
