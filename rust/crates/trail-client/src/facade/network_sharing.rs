//! Sharing this Mac's capture proxy with devices on the network.

use trail_client_models::{TrailNetworkSharingChange, TrailNetworkSharingInvitation, TrailNetworkSharingStatus};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn network_sharing(&self) -> TrailClientResult<TrailNetworkSharingStatus> {
        mapped(send!(self, get_network_sharing))
    }

    pub async fn change_network_sharing(
        &self,
        change: TrailNetworkSharingChange,
    ) -> TrailClientResult<TrailNetworkSharingStatus> {
        mapped(send!(self, change_network_sharing, change.into()))
    }

    pub async fn start_network_sharing_invitation(&self) -> TrailClientResult<TrailNetworkSharingInvitation> {
        mapped(send!(self, start_network_sharing_invitation))
    }

    pub async fn end_network_sharing_invitations(&self) -> TrailClientResult<()> {
        send!(self, end_network_sharing_invitations);
        Ok(())
    }
}
