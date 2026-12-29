//! Action batches and assertions: the plan's result and each step's own answer, mapped by the same
//! functions as the single calls.

use std::time::SystemTime;

use time::OffsetDateTime;
use trail_api as api;
use trail_application::{ApplicationLaunchOptions, url_string_with_scheme};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_runtime::{SynchronizationResult, SynchronizationWaitRequest};
use trail_session::{
    ActionPlan, ActionPlanApplicationOperation, ActionPlanResult, ActionPlanResultVerdict, ActionPlanStep,
    ActionPlanStepCall, ActionPlanStepDetail, ActionPlanStepResult, ActionPlanStepResultVerdict, SecretMask,
};
use trail_tool_calls::{
    ToolCall, ToolCallApplication, ToolCallDecoder, ToolCallDefaults, ToolCallError, ToolCallObject, ToolCallStep,
    ToolCallValue, ToolCallVariables,
};
use uuid::Uuid;

use crate::core::applications::application_operation_kind;
use crate::core::input::{input_action_request, input_action_response};
use crate::core::mapping::{clamped, same_variants, wire_date};
use crate::core::waits::{scroll_request, scroll_response, synchronization_wait_response, wait_request};

pub const ACTION_BATCH_MAXIMUM_STEPS: usize = 20;
pub const ACTION_BATCH_MAXIMUM_STEP_BYTES: usize = 16 * 1024;
pub const ACTION_BATCH_MAXIMUM_SECRETS: usize = 32;

/// What a batch request becomes once every step is checked; nothing has run.
#[derive(Debug)]
pub struct ActionBatchValidated {
    pub plan: ActionPlan,
    pub mask: SecretMask,
}

/// The client a plan's requests are built for, as a single call carries it.
#[derive(Debug, Clone, Copy)]
pub struct ActionPlanClient<'a> {
    pub device_id: &'a str,
    pub kind: api::ClientKind,
    pub instance_id: &'a str,
}

/// Reads and checks every step. Must run with the reader of `AgentScreenReferences` set, so `@eN`
/// resolves against what this reader was shown.
pub fn validate_action_batch(request: &api::ActionBatchRequest) -> TrailResult<ActionBatchValidated> {
    if !(1..=ACTION_BATCH_MAXIMUM_STEPS).contains(&request.steps.len()) {
        return Err(invalid_steps(format!(
            "A batch has 1 to {ACTION_BATCH_MAXIMUM_STEPS} steps; split a longer flow into several batches."
        )));
    }
    let bytes = serde_json::to_vec(&request.steps)
        .map_err(|_| TrailError::new(TrailErrorCode::InvalidArgument, "The steps are not JSON."))?
        .len();
    if bytes > ACTION_BATCH_MAXIMUM_STEP_BYTES {
        return Err(invalid_steps(format!(
            "The steps take {bytes} bytes; a batch takes at most {ACTION_BATCH_MAXIMUM_STEP_BYTES}."
        )));
    }
    let secrets = request.secrets.clone().unwrap_or_default();
    if secrets.len() > ACTION_BATCH_MAXIMUM_SECRETS {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            format!("A batch takes at most {ACTION_BATCH_MAXIMUM_SECRETS} secrets."),
        ));
    }
    let objects: Vec<ToolCallObject> = request
        .steps
        .iter()
        .map(|step| step.iter().map(|(key, value)| (key.clone(), ToolCallValue::from(value.clone()))).collect())
        .collect();
    require_no_navigation_with_variables(&objects)?;
    let decoded = objects
        .iter()
        .enumerate()
        .map(|(index, object)| {
            ToolCallDecoder::decode(object, index, &secrets, Some(&ToolCallDecoder::BATCH_VARIABLE_ARGUMENTS))
                .map_err(|error| tool_call_refusal(&error))
        })
        .collect::<TrailResult<Vec<_>>>()?;
    let client = ActionPlanClient {
        device_id: &request.device_id,
        kind: request.client_kind,
        instance_id: &request.client_instance_id,
    };
    let steps = action_plan_steps(&decoded, client)?;
    Ok(ActionBatchValidated { plan: ActionPlan::new(steps), mask: SecretMask::new(secrets.into_values()) })
}

fn invalid_steps(message: String) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", "steps")
}

/// A batch that opens a URL never fills `${NAME}`: the page it opens could be anyone's, and the
/// value typed into it would leave the device.
fn require_no_navigation_with_variables(objects: &[ToolCallObject]) -> TrailResult<()> {
    if objects.iter().all(|object| ToolCallVariables::names_in_step(object).is_empty()) {
        return Ok(());
    }
    let Some(index) = objects.iter().position(|object| object.contains_key("open_url")) else { return Ok(()) };
    let message = format!(
        "Step {} (open_url): a batch that opens a URL cannot use ${{NAME}}; open it in its own call first.",
        index + 1
    );
    Err(TrailError::new(TrailErrorCode::InvalidArgument, message)
        .detail("step", (index + 1).to_string())
        .detail("tool", "open_url"))
}

/// A step that does not decode, as the error every client reads.
pub fn tool_call_refusal(error: &ToolCallError) -> TrailError {
    let mut refusal = TrailError::new(TrailErrorCode::InvalidArgument, error.to_string())
        .detail("step", (error.step + 1).to_string());
    if let Some(tool) = &error.tool {
        refusal = refusal.detail("tool", tool.clone());
    }
    if let Some(field) = &error.field {
        refusal = refusal.detail("field", field.clone());
    }
    refusal
}

/// Each decoded step as the runtime runs it; a step its own call would refuse names itself.
pub fn action_plan_steps(decoded: &[ToolCallStep], client: ActionPlanClient) -> TrailResult<Vec<ActionPlanStep>> {
    decoded
        .iter()
        .map(|step| {
            action_plan_step(step, client).map_err(|mut error| {
                error.details.retain(|detail| detail.key != "step" && detail.key != "tool");
                let number = (step.index + 1).to_string();
                error.details.insert(0, TrailErrorDetail::new("step", number));
                error.details.insert(1, TrailErrorDetail::new("tool", step.tool.clone()));
                error.message = format!("Step {} ({}): {}", step.index + 1, step.tool, error.message);
                error.causes.clear();
                error
            })
        })
        .collect()
}

/// The step as the runtime runs it, mapped by the single call's own wire mapper.
fn action_plan_step(step: &ToolCallStep, client: ActionPlanClient) -> TrailResult<ActionPlanStep> {
    let device_id = client.device_id.to_owned();
    let client_instance_id = client.instance_id.to_owned();
    let call = match &step.call {
        ToolCall::Input(input) => {
            let mapped = input_action_request(&api::InputActionRequest {
                device_id,
                client_kind: client.kind,
                client_instance_id,
                action_id: Uuid::new_v4().to_string(),
                action: input.action.clone(),
                completion: input.completion.clone().unwrap_or_else(dispatch_completion),
                perception_projection: None,
                scroll_into_view: Some(input.scroll_into_view),
                expect_screen_reader: input.expect_screen_reader,
            })?;
            ActionPlanStepCall::Input {
                action: mapped.action,
                completion: input.completion.as_ref().map(|_| mapped.completion),
                scroll_into_view: mapped.scroll_into_view,
                expect_screen_reader: mapped.expect_screen_reader,
            }
        }
        ToolCall::Wait(wait) => ActionPlanStepCall::Wait(wait_request(
            &api::SynchronizationWaitRequest {
                device_id,
                client_kind: client.kind,
                client_instance_id,
                application_id: wait.application_id.clone(),
                policy: wait.policy.clone(),
                baseline: None,
                visual_baseline: None,
                perception_projection: None,
                element: wait.element.clone(),
            },
            step.inherits_scenario_timeout,
        )?),
        ToolCall::AssertElement(assertion) => ActionPlanStepCall::AssertElement(assertion_wait_request(
            assertion.element.clone(),
            assertion.application_id.clone(),
            assertion.timeout_milliseconds,
            assertion.poll_interval_milliseconds,
            step.inherits_scenario_timeout,
            client,
        )?),
        ToolCall::Scroll(scroll) => ActionPlanStepCall::Scroll(scroll_request(&api::ScrollRequest {
            device_id,
            client_kind: client.kind,
            client_instance_id,
            application_id: scroll.application_id.clone(),
            until: scroll.until.clone(),
            direction: scroll.direction,
            within: scroll.within.clone(),
            max_swipes: scroll.max_swipes,
            timeout_ms: scroll.timeout_milliseconds,
            perception_projection: None,
            expect_screen_reader: scroll.expect_screen_reader,
        })?),
        ToolCall::Notification(operation) => ActionPlanStepCall::Notification(operation.clone()),
        ToolCall::Application(application) => ActionPlanStepCall::Application(plan_application_operation(application)?),
    };
    Ok(ActionPlanStep {
        index: step.index,
        tool: step.tool.clone(),
        title: step.title.clone(),
        summary: step.summary.clone(),
        timeout_milliseconds: step.timeout_milliseconds.map(|value| u64::try_from(value).unwrap_or(0)),
        call,
    })
}

/// An element wait whose unmet condition is a failed assertion.
pub fn element_assertion_wait_request(
    source: &api::ElementAssertionRequest,
) -> TrailResult<SynchronizationWaitRequest> {
    assertion_wait_request(
        source.element.clone(),
        source.application_id.clone(),
        Some(source.timeout_milliseconds),
        source.poll_interval_milliseconds,
        false,
        ActionPlanClient {
            device_id: &source.device_id,
            kind: source.client_kind,
            instance_id: &source.client_instance_id,
        },
    )
}

fn assertion_wait_request(
    element: api::ElementWaitCondition,
    application_id: Option<String>,
    timeout_milliseconds: Option<i64>,
    poll_interval_milliseconds: Option<i64>,
    inherits_scenario_timeout: bool,
    client: ActionPlanClient,
) -> TrailResult<SynchronizationWaitRequest> {
    let timeout = timeout_milliseconds.unwrap_or(ToolCallDefaults::SYNCHRONIZATION_TIMEOUT_MILLISECONDS);
    wait_request(
        &api::SynchronizationWaitRequest {
            device_id: client.device_id.to_owned(),
            client_kind: client.kind,
            client_instance_id: client.instance_id.to_owned(),
            application_id: application_id.clone(),
            policy: api::InputCompletionPolicy {
                mode: api::SynchronizationMode::Element,
                signal: None,
                application_id,
                timeout_milliseconds: timeout,
                poll_interval_milliseconds: poll_interval_milliseconds
                    .unwrap_or_else(|| ToolCallDefaults::POLL_INTERVAL_MILLISECONDS.min(timeout)),
                quiet_window_milliseconds: ToolCallDefaults::QUIET_WINDOW_MILLISECONDS.min(timeout),
                visual_difference_threshold_permille: None,
            },
            baseline: None,
            visual_baseline: None,
            perception_projection: None,
            element: Some(element),
        },
        inherits_scenario_timeout,
    )
}

/// The completion of a step that names none, only to pass the single call's checks: the plan
/// applies its own default.
fn dispatch_completion() -> api::InputCompletionPolicy {
    api::InputCompletionPolicy {
        mode: api::SynchronizationMode::Dispatch,
        signal: None,
        application_id: None,
        timeout_milliseconds: ToolCallDefaults::SYNCHRONIZATION_TIMEOUT_MILLISECONDS,
        poll_interval_milliseconds: ToolCallDefaults::POLL_INTERVAL_MILLISECONDS,
        quiet_window_milliseconds: ToolCallDefaults::QUIET_WINDOW_MILLISECONDS,
        visual_difference_threshold_permille: None,
    }
}

fn plan_application_operation(source: &ToolCallApplication) -> TrailResult<ActionPlanApplicationOperation> {
    use ActionPlanApplicationOperation as Step;
    use api::ApplicationOperation as Wire;
    let application_id = source.application_id.clone();
    let missing =
        |message: &str, field: &str| TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field);
    Ok(match source.operation {
        Wire::Launch => Step::Launch(
            application_id,
            ApplicationLaunchOptions {
                relaunch: source.relaunch.unwrap_or(false),
                arguments: source.arguments.clone().unwrap_or_default(),
            },
        ),
        Wire::Activate => Step::Activate(application_id),
        Wire::Terminate => Step::Terminate(application_id),
        Wire::Uninstall => {
            Step::Uninstall(application_id.ok_or_else(|| missing("uninstall needs applicationId.", "applicationId"))?)
        }
        Wire::Reset => Step::Reset(application_id),
        Wire::ClearData => Step::ClearData(application_id),
        Wire::OpenUrl => Step::OpenUrl(
            source
                .url
                .as_deref()
                .and_then(url_string_with_scheme)
                .ok_or_else(|| missing("url is an absolute URL.", "url"))?,
        ),
        operation @ (Wire::Select | Wire::Install) => {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("{} cannot run in a batch.", operation.as_str()),
            ));
        }
    })
}

pub fn action_batch_result(
    source: &ActionPlanResult,
    batch_id: &str,
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
    projection: api::PerceptionProjection,
) -> TrailResult<api::ActionBatchResult> {
    Ok(api::ActionBatchResult {
        batch_id: batch_id.to_owned(),
        device_id: device_id.as_str().to_owned(),
        verdict: action_batch_verdict(source.verdict),
        started_at: date(source.started_at),
        finished_at: source.finished_at.map(date),
        stopped_at: source.stopped_at.map(index),
        steps: source.steps.iter().map(step_result).collect(),
        synchronization: source
            .synchronization
            .as_ref()
            .map(|value| synchronization(value, correlation_id, version, projection))
            .transpose()?,
    })
}

/// The result with what each step's own call answered.
pub fn action_batch_detail(
    source: &ActionPlanResult,
    batch_id: &str,
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ActionBatchDetail> {
    let result = action_batch_result(
        source,
        batch_id,
        device_id,
        correlation_id,
        version,
        api::PerceptionProjection::Canonical,
    )?;
    let steps = source
        .steps
        .iter()
        .filter_map(|step| step.detail.as_ref().map(|detail| (step.index, detail)))
        .map(|(position, detail)| step_detail(position, detail, device_id, correlation_id, version))
        .collect::<TrailResult<Vec<_>>>()?;
    Ok(api::ActionBatchDetail { result, steps })
}

fn step_result(step: &ActionPlanStepResult) -> api::ActionBatchStepResult {
    api::ActionBatchStepResult {
        index: index(step.index),
        title: step.title.clone(),
        tool: step.tool.clone(),
        summary: step.summary.clone(),
        verdict: action_batch_step_verdict(step.verdict),
        code: step.code.clone(),
        message: step.message.clone(),
        duration_milliseconds: step.duration_milliseconds.map(clamped),
        effect_uncertain: step.effect_uncertain.then_some(true),
        note: step.note.clone(),
    }
}

fn step_detail(
    position: usize,
    detail: &ActionPlanStepDetail,
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ActionBatchStepDetail> {
    let canonical = api::PerceptionProjection::Canonical;
    let mut wire = api::ActionBatchStepDetail {
        index: index(position),
        receipt: None,
        synchronization: None,
        scroll: None,
        element: None,
        application_operation: None,
        application_id: None,
    };
    match detail {
        ActionPlanStepDetail::Input(receipt) => {
            wire.receipt = Some(input_action_response(receipt, correlation_id, version, canonical)?.receipt);
        }
        ActionPlanStepDetail::Synchronization(value) => {
            wire.synchronization = Some(synchronization(value, correlation_id, version, canonical)?);
        }
        ActionPlanStepDetail::Scroll(scroll) => {
            let response = scroll_response(scroll, device_id, correlation_id, version, canonical)?;
            wire.scroll = Some(response.scroll);
            wire.element = response.element;
        }
        ActionPlanStepDetail::Application { receipt, settled } => {
            wire.application_operation = Some(application_operation_kind(receipt.operation));
            wire.application_id = receipt.application_id.clone();
            wire.synchronization =
                settled.as_ref().map(|value| synchronization(value, correlation_id, version, canonical)).transpose()?;
        }
    }
    Ok(wire)
}

fn synchronization(
    source: &SynchronizationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
    projection: api::PerceptionProjection,
) -> TrailResult<api::SynchronizationResult> {
    Ok(synchronization_wait_response(source, correlation_id, version, projection)?.result)
}

fn date(source: SystemTime) -> String {
    wire_date(OffsetDateTime::from(source))
}

fn index(source: usize) -> i64 {
    i64::try_from(source).unwrap_or(i64::MAX)
}

same_variants!(pub fn action_batch_verdict(ActionPlanResultVerdict) -> api::ActionBatchVerdict {
    Running, Passed, Failed, Cancelled,
});

same_variants!(pub fn action_batch_step_verdict(ActionPlanStepResultVerdict) -> api::ActionBatchStepVerdict {
    Pending, Running, Passed, Failed, Skipped,
});
