//! The build path is meaningful only on the host where the caller selected it.
use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listInstances" => list,
    "openInstance" => open,
    "discardInstance" => discard,
}

fn local(call: &Call) -> TrailResult<()> {
    if call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "App instances require a local connection."));
    }
    // The transport keeps the request's own permit. This only refuses a daemon that is closing.
    call.application().require_admission()
}

async fn list(call: Call) -> OperationResult {
    local(&call)?;
    OperationReply::json(&trail_wire::instances_response(
        call.application().runtime().instances().list(),
        call.correlation_id(),
        call.version(),
    ))
}

async fn open(call: Call) -> OperationResult {
    local(&call)?;
    let request: api::OpenInstanceRequest = call.body()?;
    let app = call.application();
    let instance = app
        .runtime()
        .instances()
        .open_configured(
            request.build.into(),
            trail_instance::OpenOptions {
                port: request.loopback_port,
                device_sound: request.device_sound,
                default_sound: app.capture_settings().effective_sound(None),
                metro: request.metro.unwrap_or(false),
                foldable: request.foldable.unwrap_or(false),
                offline: request.offline.unwrap_or(false),
            },
        )
        .await?;
    OperationReply::json(&api::AppInstanceResponse {
        instance: trail_wire::app_instance(instance),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn discard(call: Call) -> OperationResult {
    local(&call)?;
    let request: api::DiscardInstanceRequest = call.body()?;
    let caller = match (request.client_kind, request.client_instance_id) {
        (Some(kind), Some(id)) => Some(call.owner(kind, &id, "discardInstance")?),
        (None, None) => None,
        _ => {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Pass clientKind and clientInstanceId together.",
            )
            .into());
        }
    };
    call.application().discard_instance(DeviceId::parse(&request.device_id)?, caller.as_ref()).await?;
    list(call).await
}
