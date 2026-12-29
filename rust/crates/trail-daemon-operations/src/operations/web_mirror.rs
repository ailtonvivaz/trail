//! The mirror page for this computer's browsers: read, turned on and turned off from this computer
//! only.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::WebMirrorSnapshot;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getWebMirror" => read,
    "changeWebMirror" => change,
}

async fn read(call: Call) -> OperationResult {
    refuse_remote(&call)?;
    status(&call, &call.application().web_mirror().snapshot())
}

async fn change(call: Call) -> OperationResult {
    refuse_remote(&call)?;
    let request: api::WebMirrorChangeRequest = call.body()?;
    let snapshot = call.application().web_mirror().set_enabled(request.enabled).await?;
    status(&call, &snapshot)
}

fn refuse_remote(call: &Call) -> TrailResult<()> {
    if call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "This operation is not available remotely."));
    }
    Ok(())
}

fn status(call: &Call, snapshot: &WebMirrorSnapshot) -> OperationResult {
    OperationReply::json(&trail_wire::web_mirror_status_response(snapshot, call.correlation_id(), call.version()))
}
