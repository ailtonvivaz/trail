//! What is on the screen, and waiting for it.

use std::time::Instant;

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};
use trail_daemon_application::read_past_mutations;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    AgentPerceptionBudget, AgentPerceptionProjector, PerceptionLayer, PerceptionRequest, PerceptionSnapshot,
};
use trail_wire::{AgentScreenReader, AgentScreenReferences};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

/// Timings of perception requests, in debug.
static LOG: Logger = Logger::new(Area::Daemon, "perception");

operations! {
    "capturePerceptionSnapshot" => snapshot,
    "waitForSynchronization" => wait,
}

/// Keeps what the `@eN` of the screen just shown to an agent name.
pub(super) fn record_agent_screen(screen: Option<&PerceptionSnapshot>, reader: &AgentScreenReader) {
    if let Some(screen) = screen {
        AgentScreenReferences::shared().record(&AgentPerceptionProjector::default().project(screen), reader);
    }
}

async fn snapshot(call: Call) -> OperationResult {
    let request: api::PerceptionSnapshotRequest = call.body()?;
    let started = Instant::now();
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let owner = call.reader_owner(&reader, "perception.snapshot")?;
    let target = request.application_id.map(PerceptionRequest::new).transpose()?;
    let canonical = read_past_mutations(
        |error: &TrailError| error.code == TrailErrorCode::ObservationStale,
        || call.application().capture_perception_snapshot(&device_id, &owner, target.clone()),
    )
    .await?;
    let captured = Instant::now();
    let projection = request.projection.unwrap_or(api::PerceptionProjection::Canonical);
    let result = match projection {
        api::PerceptionProjection::Canonical => canonical,
        api::PerceptionProjection::Agent => {
            let layers = request.include.unwrap_or_default().into_iter().map(|layer| match layer {
                api::PerceptionLayer::Keyboard => PerceptionLayer::Keyboard,
                api::PerceptionLayer::Offscreen => PerceptionLayer::Offscreen,
            });
            AgentPerceptionProjector::new(AgentPerceptionBudget::default(), layers.collect()).project(&canonical)
        }
    };
    let projected = Instant::now();
    if projection == api::PerceptionProjection::Agent {
        AgentScreenReferences::shared().record(&result, &reader);
    }
    let body = trail_wire::explicit_perception_snapshot(&result, call.correlation_id(), call.version())?;
    // The daemon's side of a snapshot: the Runtime capture, the agent projection and the wire
    // mapping. JSON encoding and transport come after this line.
    LOG.debug(
        "snapshot request",
        &[
            ("projection", LogValue::public(projection.as_str())),
            ("elements", LogValue::public(result.elements.len())),
            ("runtimeUs", LogValue::public((captured - started).as_micros())),
            ("projectUs", LogValue::public((projected - captured).as_micros())),
            ("wireUs", LogValue::public(projected.elapsed().as_micros())),
        ],
    );
    OperationReply::json(&body)
}

async fn wait(call: Call) -> OperationResult {
    let request: api::SynchronizationWaitRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let wait = AgentScreenReferences::with_reader_sync(Some(reader.clone()), || {
        trail_wire::synchronization_wait_request(&request)
    })?;
    let owner = call.reader_owner(&reader, format!("synchronization.{}", wait.policy.mode.as_str()))?;
    let result = call.application().wait_for_synchronization(&device_id, &owner, wait).await?;
    let projection = request.perception_projection.unwrap_or(api::PerceptionProjection::Canonical);
    if projection == api::PerceptionProjection::Agent {
        record_agent_screen(result.snapshot_after_settling(), &reader);
    }
    OperationReply::json(&trail_wire::synchronization_wait_response(
        &result,
        call.correlation_id(),
        call.version(),
        projection,
    )?)
}
