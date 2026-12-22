//! Action batches and assertions: the plan's result and each step's own answer, mapped by the same
//! functions as the single calls.

use std::time::SystemTime;

use time::OffsetDateTime;
use trail_api as api;
use trail_base::{DeviceId, TrailResult};
use trail_runtime::{SynchronizationResult, SynchronizationWaitRequest};
use trail_session::{
    ActionPlanResult, ActionPlanResultVerdict, ActionPlanStepDetail, ActionPlanStepResult, ActionPlanStepResultVerdict,
};

use crate::core::applications::application_operation_kind;
use crate::core::input::input_action_response;
use crate::core::mapping::{clamped, same_variants, wire_date};
use crate::core::waits::{scroll_response, synchronization_wait_request, synchronization_wait_response};

pub const ACTION_BATCH_MAXIMUM_STEPS: usize = 20;
pub const ACTION_BATCH_MAXIMUM_STEP_BYTES: usize = 16 * 1024;
pub const ACTION_BATCH_MAXIMUM_SECRETS: usize = 32;

/// How long an element assertion that names no timeout waits, how often it reads, and how long the
/// screen must hold still: the batch and the assertion route share them.
const ASSERTION_POLL_INTERVAL_MILLISECONDS: i64 = 100;
const ASSERTION_QUIET_WINDOW_MILLISECONDS: i64 = 300;

/// An element wait whose unmet condition is a failed assertion.
pub fn element_assertion_wait_request(
    source: &api::ElementAssertionRequest,
) -> TrailResult<SynchronizationWaitRequest> {
    let timeout = source.timeout_milliseconds;
    synchronization_wait_request(&api::SynchronizationWaitRequest {
        device_id: source.device_id.clone(),
        client_kind: source.client_kind,
        client_instance_id: source.client_instance_id.clone(),
        application_id: source.application_id.clone(),
        policy: api::InputCompletionPolicy {
            mode: api::SynchronizationMode::Element,
            signal: None,
            application_id: source.application_id.clone(),
            timeout_milliseconds: timeout,
            poll_interval_milliseconds: source
                .poll_interval_milliseconds
                .unwrap_or_else(|| ASSERTION_POLL_INTERVAL_MILLISECONDS.min(timeout)),
            quiet_window_milliseconds: ASSERTION_QUIET_WINDOW_MILLISECONDS.min(timeout),
            visual_difference_threshold_permille: None,
        },
        baseline: None,
        visual_baseline: None,
        perception_projection: None,
        element: Some(source.element.clone()),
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
