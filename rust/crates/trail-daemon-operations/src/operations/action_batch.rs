//! Action batches and element assertions.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::SynchronizationTerminal;
use trail_wire::AgentScreenReferences;
use uuid::Uuid;

use super::operations;
use super::perception::record_agent_screen;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "runActionBatch" => run,
    "readActionBatch" => read,
    "cancelActionBatch" => cancel,
    "assertElement" => assert_element,
}

async fn run(call: Call) -> OperationResult {
    let request: api::ActionBatchRequest = call.body()?;
    let batch_id = lowercase_uuid(&request.batch_id)?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    // Every `@eN` resolves now, against what this reader was shown, before any step runs.
    let validated =
        AgentScreenReferences::with_reader_sync(Some(reader.clone()), || trail_wire::validate_action_batch(&request))?;
    let owner = call.reader_owner(&reader, "batch")?;
    let result =
        call.application().run_action_batch(batch_id, &device_id, owner, validated.plan, validated.mask).await?;
    let projection = request.perception_projection.unwrap_or(api::PerceptionProjection::Canonical);
    if projection == api::PerceptionProjection::Agent {
        record_agent_screen(result.synchronization.as_ref().and_then(|value| value.snapshot_after_settling()), &reader);
    }
    OperationReply::json(&api::ActionBatchResponse {
        result: trail_wire::action_batch_result(
            &result,
            batch_id,
            &device_id,
            call.correlation_id(),
            call.version(),
            projection,
        )?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

/// Batch ids are canonical lowercase UUIDs chosen by the client.
fn lowercase_uuid(text: &str) -> TrailResult<&str> {
    if Uuid::try_parse(text).is_ok_and(|uuid| uuid.hyphenated().to_string() == text) {
        return Ok(text);
    }
    Err(TrailError::new(TrailErrorCode::InvalidArgument, "A batch id is a lowercase UUID.").detail("field", "batchId"))
}

async fn read(call: Call) -> OperationResult {
    let request: api::ActionBatchQueryRequest = call.body()?;
    let entry = call.application().read_action_batch(&request.batch_id)?;
    OperationReply::json(&api::ActionBatchDetailResponse {
        detail: trail_wire::action_batch_detail(
            &entry.result,
            &request.batch_id,
            &entry.device_id,
            call.correlation_id(),
            call.version(),
        )?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn cancel(call: Call) -> OperationResult {
    let request: api::ActionBatchQueryRequest = call.body()?;
    let entry = call.application().cancel_action_batch(&request.batch_id).await?;
    OperationReply::json(&api::ActionBatchResponse {
        result: trail_wire::action_batch_result(
            &entry.result,
            &request.batch_id,
            &entry.device_id,
            call.correlation_id(),
            call.version(),
            api::PerceptionProjection::Canonical,
        )?,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn assert_element(call: Call) -> OperationResult {
    let request: api::ElementAssertionRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let wait = AgentScreenReferences::with_reader_sync(Some(reader.clone()), || {
        trail_wire::element_assertion_wait_request(&request)
    })?;
    let owner = call.reader_owner(&reader, "assertion.element")?;
    let result = call.application().wait_for_synchronization(&device_id, &owner, wait).await?;
    // A screen that could not be read is the environment's failure, never the app's.
    if result.terminal == SynchronizationTerminal::Failed {
        let code = result.failure_code.unwrap_or(TrailErrorCode::Internal);
        return Err(TrailError::new(code, format!("The assertion could not read the screen ({}).", code.as_str()))
            .retryable(true)
            .into());
    }
    let projection = request.perception_projection.unwrap_or(api::PerceptionProjection::Canonical);
    if projection == api::PerceptionProjection::Agent {
        record_agent_screen(result.snapshot_after_settling(), &reader);
    }
    OperationReply::json(&api::ElementAssertionResponse {
        passed: result.terminal == SynchronizationTerminal::Satisfied,
        result: trail_wire::synchronization_wait_response(&result, call.correlation_id(), call.version(), projection)?
            .result,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}
