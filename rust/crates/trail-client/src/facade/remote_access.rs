//! Remote access to this Mac's daemon: whether it listens, pairing and the clients it trusts.

use std::collections::BTreeSet;

use trail_api as api;
use trail_client_models::{
    TrailRemoteAccessStatus, TrailRemotePairingRequest, TrailRemotePairingSecretKind, TrailRemotePairingSession,
};
use trail_logging::{Area, LogValue, Logger};

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "remote-access");

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrailRemoteAccessAction {
    Status,
    Enable,
    Disable,
    /// Opens a pairing window for a link: the device that uses it still waits for the code and the
    /// person's approval.
    Pair,
    /// Lifts the pause three refused or expired nearby requests started.
    ResumeNearby,
    Allow {
        request_id: String,
        code: Option<String>,
    },
    Refuse {
        request_id: String,
    },
    Revoke {
        client_id: String,
    },
}

impl TrailClient {
    /// One change of remote access and the status after it.
    pub async fn perform_remote_access(
        &self,
        action: TrailRemoteAccessAction,
    ) -> TrailClientResult<TrailRemoteAccessStatus> {
        match action {
            TrailRemoteAccessAction::Status => self.remote_access(false).await,
            TrailRemoteAccessAction::Enable => self.set_remote_access(true).await,
            TrailRemoteAccessAction::Disable => self.set_remote_access(false).await,
            TrailRemoteAccessAction::Pair => {
                let session = self.start_remote_pairing(TrailRemotePairingSecretKind::Link).await?;
                let status = self.remote_access(false).await?;
                Ok(TrailRemoteAccessStatus { pairing_session: Some(session), ..status })
            }
            TrailRemoteAccessAction::ResumeNearby => self.resume_nearby_pairing().await,
            TrailRemoteAccessAction::Allow { request_id, code } => {
                self.decide_remote_pairing(&request_id, true, code).await
            }
            TrailRemoteAccessAction::Refuse { request_id } => {
                self.decide_remote_pairing(&request_id, false, None).await
            }
            TrailRemoteAccessAction::Revoke { client_id } => self.revoke_remote_client(&client_id).await,
        }
    }

    pub async fn remote_access(&self, as_approver: bool) -> TrailClientResult<TrailRemoteAccessStatus> {
        // Only an approver says so.
        let approver = as_approver.then_some("true");
        mapped(self.call(|wire| async move { wire.get_remote_access(approver).await }).await?)
    }

    pub async fn set_remote_access(&self, enabled: bool) -> TrailClientResult<TrailRemoteAccessStatus> {
        mapped(send!(self, change_remote_access, api::RemoteAccessChangeRequest { enabled }))
    }

    pub async fn start_remote_pairing(
        &self,
        kind: TrailRemotePairingSecretKind,
    ) -> TrailClientResult<TrailRemotePairingSession> {
        let request = api::RemotePairingSessionRequest::from(kind);
        let answer = self
            .call(|wire| {
                let request = &request;
                async move { wire.start_remote_pairing_session(Some(request)).await }
            })
            .await?;
        mapped(answer)
    }

    /// Turns a link pairing on and answers the status that shows it.
    pub async fn remote_access_pairing_link(&self) -> TrailClientResult<TrailRemoteAccessStatus> {
        let session = self.start_remote_pairing(TrailRemotePairingSecretKind::Link).await?;
        let mut status = self.remote_access(false).await?;
        status.pairing_session = Some(session);
        Ok(status)
    }

    pub async fn decide_remote_pairing(
        &self,
        request_id: &str,
        allow: bool,
        code: Option<String>,
    ) -> TrailClientResult<TrailRemoteAccessStatus> {
        let request = TrailRemotePairingRequest::decision_request(request_id, allow, code);
        mapped(send!(self, decide_remote_pairing, request))
    }

    pub async fn mark_remote_pairing_shown(&self, request_id: &str) -> TrailClientResult<TrailRemoteAccessStatus> {
        let request = api::RemotePairingShownRequest { request_id: request_id.to_owned() };
        mapped(send!(self, mark_remote_pairing_shown, request))
    }

    pub async fn resume_nearby_pairing(&self) -> TrailClientResult<TrailRemoteAccessStatus> {
        mapped(send!(self, resume_nearby_pairing))
    }

    pub async fn revoke_remote_client(&self, client_id: &str) -> TrailClientResult<TrailRemoteAccessStatus> {
        let request = api::RemoteClientRevocationRequest { client_id: client_id.to_owned() };
        mapped(send!(self, revoke_remote_client, request))
    }

    /// For a surface that reports the pending requests as text (the CLI, the MCP server): marks every
    /// request the status still shows as hidden, so the device may reveal its code, and answers the
    /// status with the ones that were marked. A request that cannot be marked stays as it was.
    pub async fn marking_pending_requests_shown(&self, mut status: TrailRemoteAccessStatus) -> TrailRemoteAccessStatus {
        let mut shown = BTreeSet::new();
        for request in status.pending_requests.iter().filter(|request| !request.shown) {
            match self.mark_remote_pairing_shown(&request.request_id).await {
                Ok(_) => {
                    shown.insert(request.request_id.clone());
                }
                Err(error) => LOG.debug(
                    "Could not mark a pairing request shown.",
                    &[("context", LogValue::public("status_report")), ("cause", LogValue::error(&error))],
                ),
            }
        }
        for request in &mut status.pending_requests {
            request.shown |= shown.contains(&request.request_id);
        }
        status
    }
}
