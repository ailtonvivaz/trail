//! The Sessions of the daemon.

use trail_api as api;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listSessions" => list,
    "probeSession" => probe,
}

async fn list(call: Call) -> OperationResult {
    let snapshots = call.application().session_snapshots()?;
    OperationReply::json(&trail_wire::session_list(&snapshots, call.correlation_id(), call.version()))
}

async fn probe(call: Call) -> OperationResult {
    let request: api::SessionProbeRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "session.probe")?;
    let result = call.application().probe_session(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::probe(&result, call.correlation_id(), call.version()))
}
