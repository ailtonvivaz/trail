//! Where a device plays on the host and whether anyone hears it.

use trail_api as api;
use trail_daemon_application::sound_output_requester;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getSoundOutput" => get,
    "setSoundOutput" => set,
}

async fn get(call: Call) -> OperationResult {
    let request: api::SoundOutputRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let state = call.application().sound_output(&device_id).await?;
    OperationReply::json(&trail_wire::sound_output_state(&state))
}

async fn set(call: Call) -> OperationResult {
    let request: api::SoundOutputChangeRequest = call.body()?;
    let requester = sound_output_requester(call.client_kind(request.client_kind)?, &request.client_instance_id);
    let device_id = call.device(&request.device_id).await?;
    let state = call
        .application()
        .change_sound_output(&device_id, request.output.as_deref(), request.muted, request.mute_for_agents, requester)
        .await?;
    OperationReply::json(&trail_wire::sound_output_state(&state))
}
