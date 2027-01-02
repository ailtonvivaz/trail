//! The remote access operations: the local ones turn access on and off, pair and revoke (Desktop,
//! CLI, MCP); the remote ones let a device pair through the remote listener (nearby pairing, the
//! QR/link split and approver presence included).

use std::sync::Arc;
use std::time::{Duration, SystemTime};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use time::OffsetDateTime;
use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_remote::{
    DaemonRemoteRequest, RemoteAccessService, RemoteAccessSnapshot, RemotePairingCoordinator, RemotePairingKind,
    RemotePairingRequest, RemotePairingSecretKind, RemotePairingState,
};

use super::operations;
use crate::call::Call;
use crate::{OperationFailure, OperationReply, OperationResult};

operations! {
    "getRemoteAccess" => read,
    "changeRemoteAccess" => change,
    "startRemotePairingSession" => start_pairing_session,
    "decideRemotePairing" => decide,
    "markRemotePairingShown" => mark_shown,
    "revokeRemoteClient" => revoke,
    "submitRemotePairing" => submit,
    "readRemotePairing" => read_pairing,
    "submitNearbyPairing" => submit_nearby,
    "updateNearbyPairing" => update_nearby,
    "resumeNearbyPairing" => resume_nearby,
    "renewRemoteClientCertificate" => renew_certificate,
}

async fn read(call: Call) -> OperationResult {
    let approver = match call.query_item("approver") {
        None | Some("false") => false,
        Some("true") => true,
        Some(_) => return Err(OperationFailure::RequestMismatch),
    };
    let service = local_access(&call)?;
    // A UI that can answer pairing requests says so by reading.
    if approver {
        service.note_approver(service.now()).await;
    }
    let snapshot = service.snapshot(service.now()).await?;
    OperationReply::json(&access_status_for(&snapshot, metadata(&call), approver))
}

async fn change(call: Call) -> OperationResult {
    let request: api::RemoteAccessChangeRequest = call.body()?;
    let service = local_access(&call)?;
    status(&call, &service.set_enabled(request.enabled).await?)
}

async fn start_pairing_session(call: Call) -> OperationResult {
    let request: Option<api::RemotePairingSessionRequest> = call.optional_body()?;
    let service = local_access(&call)?;
    let kind = match request.and_then(|request| request.kind) {
        Some(api::RemotePairingSecretKind::Link) => RemotePairingSecretKind::Link,
        Some(api::RemotePairingSecretKind::Qr) | None => RemotePairingSecretKind::Qr,
    };
    let opened = service.open_pairing_session(kind, service.now()).await?;
    OperationReply::json(&api::RemotePairingSession {
        session_id: opened.session.session_id,
        expires_at: date(opened.session.expires_at),
        kind: Some(match opened.session.kind {
            RemotePairingSecretKind::Link => api::RemotePairingSecretKind::Link,
            RemotePairingSecretKind::Qr => api::RemotePairingSecretKind::Qr,
        }),
        pairing_url: opened.url,
    })
}

async fn decide(call: Call) -> OperationResult {
    let request: api::RemotePairingDecisionRequest = call.body()?;
    let service = local_access(&call)?;
    let allow = request.decision == api::RemotePairingDecisionRequestDecision::Allow;
    let snapshot = service.decide(&request.request_id, allow, request.code.as_deref(), service.now()).await?;
    status(&call, &snapshot)
}

async fn mark_shown(call: Call) -> OperationResult {
    let request: api::RemotePairingShownRequest = call.body()?;
    let service = local_access(&call)?;
    status(&call, &service.mark_pairing_shown(&request.request_id, service.now()).await?)
}

async fn revoke(call: Call) -> OperationResult {
    let request: api::RemoteClientRevocationRequest = call.body()?;
    let service = local_access(&call)?;
    status(&call, &service.revoke(&request.client_id).await?)
}

async fn submit(call: Call) -> OperationResult {
    let submission: api::RemotePairingSubmission = call.body()?;
    let service = pairing_access(&call)?;
    let signing_request = decoded(&submission.signing_request)?;
    let request = service
        .submit_pairing(
            &submission.session_id,
            &submission.secret,
            &submission.device_name,
            &submission.device_model,
            &signing_request,
            source_address().as_deref(),
            service.now(),
        )
        .await?;
    OperationReply::json(&api::RemotePairingTicket {
        request_id: request.request_id,
        confirmation_code: request.confirmation_code,
        kind: Some(request_kind(request.kind)),
        metadata: metadata(&call),
    })
}

async fn read_pairing(call: Call) -> OperationResult {
    let read: api::RemotePairingReadRequest = call.body()?;
    let service = pairing_access(&call)?;
    let request = service.pairing().request(&read.request_id, service.now()).ok_or_else(|| {
        TrailError::new(TrailErrorCode::TargetNotFound, "No pairing request has that ID.")
            .detail("reason", "not_listed")
            .detail("requestId", &read.request_id)
    })?;
    if request.kind == RemotePairingKind::Nearby {
        require_code_proof(&call, None)?;
    }
    pairing_outcome(&call, request, false)
}

fn pairing_outcome(call: &Call, request: RemotePairingRequest, nearby: bool) -> OperationResult {
    OperationReply::json(&outcome(call, request, nearby))
}

fn outcome(call: &Call, request: RemotePairingRequest, nearby: bool) -> api::RemotePairingOutcome {
    api::RemotePairingOutcome {
        attempt: None,
        proof: None,
        code_verified: nearby.then_some(request.code_verified),
        attempts_exhausted: nearby.then_some(request.attempts_exhausted),
        state: outcome_state(request.state),
        shown: Some(request.is_shown()),
        request_id: request.request_id,
        client_id: request.client_id,
        certificate: request.certificate_der.map(|der| STANDARD.encode(der)),
        metadata: metadata(call),
    }
}

async fn submit_nearby(call: Call) -> OperationResult {
    let submission: api::RemoteNearbyPairingSubmission = call.body()?;
    let service = pairing_access(&call)?;
    require_code_proof(&call, Some(submission.code_proof.as_deref()))?;
    let signing_request = decoded(&submission.signing_request)?;
    let submitted = service
        .submit_nearby_pairing(
            &submission.device_name,
            &submission.device_model,
            &signing_request,
            source_address().as_deref(),
            service.now(),
        )
        .await?;
    let lifetime = Duration::from_secs_f64(RemotePairingCoordinator::NEARBY_APPROVAL_LIFETIME);
    OperationReply::json(&api::RemoteNearbyPairingTicket {
        request_id: submitted.request.request_id,
        daemon_id: submitted.daemon_id,
        mac_name: submitted.mac_name,
        code_proof: Some(trail_pairing_proof::NAME.to_owned()),
        expires_at: date(submitted.request.requested_at + lifetime),
        metadata: metadata(&call),
    })
}

/// Refuses a caller that would send the digits or compare them on the screen. `proof` is the one a
/// submission names; the later calls name none, they follow a request that did.
fn require_code_proof(call: &Call, proof: Option<Option<&str>>) -> TrailResult<()> {
    let speaks = proof.is_none_or(|name| name == Some(trail_pairing_proof::NAME));
    if !speaks || call.version() < (api::ProtocolVersion { major: 0, minor: 12 }) {
        return Err(TrailError::new(
            TrailErrorCode::Forbidden,
            "Nearby pairing requires a newer Trail on both devices. Update, or pair with the QR code.",
        )
        .detail("reason", "pairing_nearby_unsupported"));
    }
    Ok(())
}

async fn update_nearby(call: Call) -> OperationResult {
    use api::RemoteNearbyPairingUpdateOperation as Action;

    let service = pairing_access(&call)?;
    require_code_proof(&call, None)?;
    let update: api::RemoteNearbyPairingUpdate = call.body_without_null_fields()?;
    let id = &update.request_id;
    let pairing = service.pairing();
    let attempt = update.attempt.map(usize::try_from).transpose().map_err(|_| OperationFailure::RequestMismatch)?;
    let request = match (update.operation, update.proof, attempt, update.after_shown, update.after_verified) {
        (Action::Begin, Some(proof), None, None, None) => {
            let begun = pairing.begin_attempt(id, &decoded(&proof)?, service.now())?;
            return OperationReply::json(&api::RemotePairingOutcome {
                attempt: Some(begun.number as i64),
                proof: Some(STANDARD.encode(begun.proof)),
                ..outcome(&call, begun.request, true)
            });
        }
        (Action::Finish, Some(proof), Some(attempt), None, None) => {
            pairing.finish_attempt(id, attempt, &decoded(&proof)?, service.now())?
        }
        (Action::Reject, None, Some(attempt), None, None) => pairing.reject_attempt(id, attempt, service.now())?,
        (Action::Cancel, None, None, None, None) => pairing.cancel_nearby(id, service.now())?,
        (Action::Status, None, None, None, None) => nearby_request(&service, id)?,
        (Action::Wait, None, None, Some(shown), Some(verified)) => {
            // A device without a certificate cannot subscribe to the daemon's observation socket.
            // Subscribe first so a decision racing the initial snapshot cannot be lost.
            let mut changes = service.changes();
            loop {
                let current = nearby_request(&service, id)?;
                if current.state != RemotePairingState::Pending
                    || current.is_shown() != shown
                    || current.code_verified != verified
                {
                    break current;
                }
                if changes.next().await.is_none() {
                    return Err(
                        TrailError::new(TrailErrorCode::DaemonUnavailable, "The pairing service stopped.").into()
                    );
                }
            }
        }
        _ => return Err(OperationFailure::RequestMismatch),
    };
    pairing_outcome(&call, request, true)
}

fn nearby_request(service: &RemoteAccessService, id: &str) -> TrailResult<RemotePairingRequest> {
    service.pairing().request(id, service.now()).filter(|request| request.kind == RemotePairingKind::Nearby).ok_or_else(
        || {
            TrailError::new(TrailErrorCode::TargetNotFound, "No nearby pairing request has that ID.")
                .detail("reason", "not_listed")
        },
    )
}

async fn resume_nearby(call: Call) -> OperationResult {
    let service = local_access(&call)?;
    status(&call, &service.resume_nearby_pairing(service.now()).await?)
}

/// Only the device itself renews, on the connection its certificate authenticated.
async fn renew_certificate(call: Call) -> OperationResult {
    let caller = DaemonRemoteRequest::caller().ok_or_else(|| {
        TrailError::new(TrailErrorCode::Forbidden, "A certificate is renewed on the remote listener only.")
    })?;
    let client = caller
        .client
        .ok_or_else(|| TrailError::new(TrailErrorCode::Unauthenticated, "A paired client certificate is required."))?;
    let service = available(&call)?;
    let renewed = service.renew_certificate(&client.client_id, service.now()).await?;
    OperationReply::json(&api::RemoteClientCertificate {
        certificate: STANDARD.encode(renewed.der),
        expires_at: date(renewed.expires_at),
        metadata: metadata(&call),
    })
}

/// A local operation: only on the loopback listener.
fn local_access(call: &Call) -> TrailResult<Arc<RemoteAccessService>> {
    if call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "This operation is not available remotely."));
    }
    available(call)
}

/// A pairing operation: only through the remote listener.
fn pairing_access(call: &Call) -> TrailResult<Arc<RemoteAccessService>> {
    if !call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "Pairing happens on the remote listener only."));
    }
    available(call)
}

fn available(call: &Call) -> TrailResult<Arc<RemoteAccessService>> {
    call.remote_access().cloned().ok_or_else(|| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "Remote access is not available on this daemon.")
            .detail("reason", "remote_access_unavailable")
    })
}

fn source_address() -> Option<String> {
    DaemonRemoteRequest::caller().and_then(|caller| caller.source_address)
}

fn decoded(base64: &str) -> TrailResult<Vec<u8>> {
    STANDARD
        .decode(base64)
        .map_err(|_| TrailError::new(TrailErrorCode::InvalidArgument, "The request body is not valid."))
}

fn metadata(call: &Call) -> api::ResponseMetadata {
    trail_wire::metadata(call.correlation_id(), call.version())
}

fn date(source: SystemTime) -> String {
    trail_wire::wire_date(OffsetDateTime::from(source))
}

fn request_kind(kind: RemotePairingKind) -> api::RemotePairingRequestKind {
    match kind {
        RemotePairingKind::Qr => api::RemotePairingRequestKind::Qr,
        RemotePairingKind::Link => api::RemotePairingRequestKind::Link,
        RemotePairingKind::Nearby => api::RemotePairingRequestKind::Nearby,
    }
}

fn outcome_state(state: RemotePairingState) -> api::RemotePairingOutcomeState {
    match state {
        RemotePairingState::Pending => api::RemotePairingOutcomeState::Pending,
        RemotePairingState::Allowed => api::RemotePairingOutcomeState::Allowed,
        RemotePairingState::Refused => api::RemotePairingOutcomeState::Refused,
        RemotePairingState::Expired => api::RemotePairingOutcomeState::Expired,
    }
}

fn status(call: &Call, snapshot: &RemoteAccessSnapshot) -> OperationResult {
    OperationReply::json(&access_status(snapshot, metadata(call)))
}

/// A status safe to share with a local observer. Only a directed approver read carries nearby digits.
pub fn access_status(snapshot: &RemoteAccessSnapshot, metadata: api::ResponseMetadata) -> api::RemoteAccessStatus {
    access_status_for(snapshot, metadata, false)
}

fn access_status_for(
    snapshot: &RemoteAccessSnapshot,
    metadata: api::ResponseMetadata,
    approver: bool,
) -> api::RemoteAccessStatus {
    api::RemoteAccessStatus {
        enabled: snapshot.enabled,
        port: snapshot.port,
        addresses: snapshot.addresses.clone(),
        daemon_id: snapshot.daemon_id.clone(),
        fingerprint: snapshot.fingerprint.clone(),
        listening: Some(snapshot.listening),
        local_network_denied: Some(snapshot.local_network_denied),
        // The status never carries a pairing window: its URL is a bearer secret (a QR's pairs a
        // device with no approval), so whoever may read the status must not learn it. The caller
        // that opened the window keeps the URL the start-session response gave it.
        pairing_session: None,
        pending_requests: snapshot
            .pending_requests
            .iter()
            .map(|request| api::RemotePairingRequest {
                request_id: request.request_id.clone(),
                device_name: request.device_name.clone(),
                device_model: request.device_model.clone(),
                code_verified: (request.kind == RemotePairingKind::Nearby).then_some(request.code_verified),
                confirmation_code: if request.kind != RemotePairingKind::Nearby || (approver && !request.code_verified)
                {
                    request.confirmation_code.clone()
                } else {
                    String::new()
                },
                requested_at: date(request.requested_at),
                kind: Some(request_kind(request.kind)),
                origin: request.origin.clone(),
                shown: Some(request.is_shown()),
            })
            .collect(),
        clients: snapshot
            .clients
            .iter()
            .map(|client| api::RemoteClient {
                client_id: client.client_id.clone(),
                device_name: client.device_name.clone(),
                device_model: client.device_model.clone(),
                paired_at: date(client.paired_at),
                last_seen_at: client.last_seen_at.map(date),
                certificate_expires_at: client.certificate_expires_at().map(date),
            })
            .collect(),
        recent_direct_pairings: Some(
            snapshot
                .recent_direct_pairings
                .iter()
                .filter_map(|direct| {
                    Some(api::RemoteDirectPairing {
                        client_id: direct.client_id.clone()?,
                        request_id: direct.request_id.clone(),
                        device_name: direct.device_name.clone(),
                        device_model: direct.device_model.clone(),
                        origin: direct.origin.clone(),
                        paired_at: date(direct.state_since),
                    })
                })
                .collect(),
        ),
        nearby_pairing: Some(api::RemoteNearbyPairingState {
            accepting: snapshot.nearby_pairing.accepting,
            approver_present: snapshot.nearby_pairing.approver_present,
            paused_until: snapshot.nearby_pairing.paused_until.map(date),
        }),
        metadata,
    }
}
