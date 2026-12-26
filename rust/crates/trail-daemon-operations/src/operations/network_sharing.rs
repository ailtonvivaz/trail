//! Network sharing's operations, on the loopback listener only: a paired device never reaches them.

use std::sync::Arc;

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_network::{NetworkSharingService, NetworkSharingSnapshot};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "getNetworkSharing" => read,
    "changeNetworkSharing" => change,
    "startNetworkSharingInvitation" => start_invitation,
    "endNetworkSharingInvitations" => end_invitations,
}

async fn read(call: Call) -> OperationResult {
    let service = local_network_sharing(&call)?;
    status(&call, &service.snapshot()?)
}

async fn change(call: Call) -> OperationResult {
    let service = local_network_sharing(&call)?;
    let change: api::NetworkSharingChangeRequest = call.body()?;
    let snapshot = match (change.enabled, change.add_domain, change.remove_domain, change.remove_device_id) {
        (Some(enabled), None, None, None) => service.set_enabled(enabled).await?,
        (None, Some(domain), None, None) => service.add_domain(&domain)?,
        (None, None, Some(domain), None) => service.remove_domain(&domain).await?,
        (None, None, None, Some(device_id)) => service.remove_device(&device_id)?,
        _ => {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Send exactly one change: enabled, addDomain, removeDomain or removeDeviceId.",
            )
            .into());
        }
    };
    status(&call, &snapshot)
}

async fn start_invitation(call: Call) -> OperationResult {
    let invitation = local_network_sharing(&call)?.start_invitation()?;
    OperationReply::json(&trail_wire::network_sharing_invitation_response(
        invitation,
        call.correlation_id(),
        call.version(),
    ))
}

async fn end_invitations(call: Call) -> OperationResult {
    let service = local_network_sharing(&call)?;
    service.end_invitations();
    status(&call, &service.snapshot()?)
}

fn local_network_sharing(call: &Call) -> TrailResult<Arc<NetworkSharingService>> {
    if call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "This operation is not available remotely."));
    }
    Ok(call.application().network_sharing().clone())
}

fn status(call: &Call, snapshot: &NetworkSharingSnapshot) -> OperationResult {
    OperationReply::json(&trail_wire::network_sharing_status_response(snapshot, call.correlation_id(), call.version()))
}
