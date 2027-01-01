//! The remote access operations: the local ones turn access on, pair and revoke, the remote ones let a
//! device pair and renew. No listener: who sent a request is set as the listener sets it.

use std::sync::Arc;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{TrailError, TrailErrorCode};
use trail_daemon_operations::{
    OperationBody, OperationFailure, OperationReply, OperationRequest, OperationResult, OperationServices,
    OperationTable,
};
use trail_pairing_proof::DeviceAttempt;
use trail_remote::testing::{TestDeviceKey, check_answer};
use trail_remote::{
    DaemonRemoteRequest, DaemonRemoteRequestCaller, PairingLinkItem, RemoteAccessService, RemoteAccessServiceOptions,
    RemoteClientRecord, RemotePairingSecretKind, TrailPairingLinkFormat, TrailRemotePairingKey,
};

use crate::support::Daemon;

struct Remote {
    daemon: Daemon,
    service: Arc<RemoteAccessService>,
    _directory: tempfile::TempDir,
}

impl Remote {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let mut options = RemoteAccessServiceOptions::new(directory.path().join("remote-access"), None);
        options.mac_name = "Test Mac".to_owned();
        // No multicast lookup in tests: a LAN-looking origin would wait out its timeout.
        options.name_resolver = Arc::new(|_, _| Box::pin(async { None }));
        let service = Arc::new(RemoteAccessService::new(options));
        let mut daemon = Daemon::new();
        daemon.table = OperationTable::new(OperationServices {
            application: daemon.application.clone(),
            remote_access: Some(service.clone()),
        });
        Self { daemon, service, _directory: directory }
    }

    async fn enabled() -> Self {
        let remote = Self::new();
        remote.service.set_enabled(true).await.unwrap();
        remote
    }

    /// The operation as the loopback listener serves it.
    async fn local(&self, operation_id: &str, body: Value) -> OperationResult {
        self.daemon.serve(operation_id, &body).await
    }

    /// The operation as the remote listener serves it to `caller`.
    async fn from(&self, caller: &DaemonRemoteRequestCaller, operation_id: &str, body: Value) -> OperationResult {
        DaemonRemoteRequest::with_caller(Some(caller.clone()), self.daemon.serve_remote(operation_id, &body)).await
    }

    async fn request_as_older_mobile(&self, operation_id: &str, body: Value) -> OperationResult {
        let request = OperationRequest {
            path: Default::default(),
            query: Default::default(),
            body: body.to_string().into_bytes(),
            correlation_id: "pairing".to_owned(),
            protocol_version: ProtocolVersion { major: 0, minor: 11 },
            client_name: None,
            through_remote: true,
        };
        let operation = self.daemon.table.serve(operation_id, request).unwrap();
        DaemonRemoteRequest::with_caller(Some(unpaired()), operation).await
    }

    async fn status(&self, approver: bool) -> Value {
        let query: &[(&str, &str)] = if approver { &[("approver", "true")] } else { &[] };
        reply(self.daemon.addressed("getRemoteAccess", &[], query).await)
    }

    async fn pair_by_qr(&self, key: &TestDeviceKey) {
        let (session_id, secret) = self.window(RemotePairingSecretKind::Qr).await;
        let body = submission(&session_id, &secret, "iPhone", key);
        reply(self.from(&unpaired(), "submitRemotePairing", body).await);
    }

    async fn window(&self, kind: RemotePairingSecretKind) -> (String, String) {
        let window = self.service.open_pairing_session(kind, self.service.now()).await.unwrap();
        (field(&window.url, "s"), field(&window.url, "k"))
    }

    fn client(&self) -> RemoteClientRecord {
        self.service.clients().list().unwrap().remove(0)
    }
}

fn reply(result: OperationResult) -> Value {
    match result {
        Ok(OperationReply { status: 200, body: OperationBody::Json(body), .. }) => body,
        other => panic!("expected a JSON body, got {other:?}"),
    }
}

fn refused(result: OperationResult) -> TrailError {
    match result {
        Err(OperationFailure::Trail(error)) => error,
        other => panic!("expected a refusal, got {other:?}"),
    }
}

fn unpaired() -> DaemonRemoteRequestCaller {
    DaemonRemoteRequestCaller { client: None, source_address: Some("192.0.2.9".to_owned()) }
}

fn paired(client: RemoteClientRecord) -> DaemonRemoteRequestCaller {
    DaemonRemoteRequestCaller { client: Some(client), source_address: Some("192.0.2.9".to_owned()) }
}

fn field(url: &str, name: &str) -> String {
    TrailPairingLinkFormat::items(url)
        .unwrap()
        .into_iter()
        .find(|item: &PairingLinkItem| item.name == name)
        .and_then(|item| item.value)
        .unwrap()
}

fn signing_request(key: &TestDeviceKey) -> String {
    STANDARD.encode(key.signing_request("iPhone"))
}

fn submission(session_id: &str, secret: &str, device_name: &str, key: &TestDeviceKey) -> Value {
    json!({
        "sessionId": session_id,
        "secret": secret,
        "deviceName": device_name,
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(key),
    })
}

fn certified_key(certificate: &Value) -> Vec<u8> {
    let der = STANDARD.decode(certificate.as_str().unwrap()).unwrap();
    trail_remote::x509::read_certificate(&der).unwrap().subject_public_key_info
}

#[tokio::test]
async fn a_device_pairs_by_qr_reads_its_certificate_and_is_revoked() {
    let remote = Remote::new();
    let enabled = reply(remote.local("changeRemoteAccess", json!({ "enabled": true })).await);
    assert_eq!(enabled["enabled"], true);

    let session = reply(remote.daemon.serve_bytes("startRemotePairingSession", Vec::new()).await);
    let url = session["pairingURL"].as_str().unwrap();
    // The link is a universal link whose fields all sit in the fragment: nothing a server could read.
    assert!(url.starts_with("https://gettrail.dev/pair#"), "{url}");
    assert!(!url.contains('?'), "{url}");
    assert_eq!(field(url, "s"), session["sessionId"].as_str().unwrap());
    assert_eq!(field(url, "fp").len(), 64);

    let key = TestDeviceKey::generate();
    let body = submission(&field(url, "s"), &field(url, "k"), "iPhone de Ada", &key);
    let ticket = reply(remote.from(&unpaired(), "submitRemotePairing", body).await);

    // The QR's secret is the person's act of presence: nothing waits for an answer.
    let status = remote.status(false).await;
    assert_eq!(status["clients"].as_array().unwrap().len(), 1);
    assert_eq!(status["clients"][0]["deviceName"], "iPhone de Ada");
    assert_eq!(status["pendingRequests"], json!([]));

    let read = json!({ "requestId": ticket["requestId"] });
    let outcome = reply(remote.from(&unpaired(), "readRemotePairing", read).await);
    assert_eq!(outcome["state"], "allowed");
    assert_eq!(certified_key(&outcome["certificate"]), key.subject_public_key_info());

    let revocation = json!({ "clientId": outcome["clientId"] });
    let revoked = reply(remote.local("revokeRemoteClient", revocation).await);
    assert_eq!(revoked["clients"], json!([]));
}

#[tokio::test]
async fn local_operations_refuse_remote_callers_and_pairing_refuses_local_ones() {
    let remote = Remote::new();
    let record = RemoteClientRecord {
        client_id: "client-ada".to_owned(),
        device_name: "iPhone".to_owned(),
        device_model: "iPhone18,1".to_owned(),
        key_fingerprint: "a".repeat(64),
        certificate_der: vec![1],
        paired_at: remote.service.now(),
        last_seen_at: None,
    };
    let local = refused(remote.from(&paired(record), "getRemoteAccess", json!({})).await);
    assert_eq!(local.code, TrailErrorCode::Forbidden);

    let pairing = refused(remote.local("readRemotePairing", json!({ "requestId": "req-x" })).await);
    assert_eq!(pairing.code, TrailErrorCode::Forbidden);
}

#[tokio::test]
async fn a_qr_secret_pairs_directly_and_a_link_secret_waits_for_the_code() {
    let remote = Remote::enabled().await;
    let (qr_session, qr_secret) = remote.window(RemotePairingSecretKind::Qr).await;
    let (link_session, link_secret) = remote.window(RemotePairingSecretKind::Link).await;
    // Distinct secrets and windows; copying the link did not close the QR.
    assert_ne!(qr_secret, link_secret);
    assert_ne!(qr_session, link_session);
    let pairing = remote.service.pairing();
    let open = pairing.active_session(RemotePairingSecretKind::Qr, remote.service.now()).unwrap();
    assert_eq!(open.session_id, qr_session);
    // The service's own view shows the QR's window only: the link secret never appears in it.
    let snapshot = remote.service.snapshot(remote.service.now()).await.unwrap();
    assert_eq!(snapshot.pairing_session.map(|session| session.session_id), Some(qr_session.clone()));
    assert!(!snapshot.pairing_url.unwrap().contains(&link_secret));

    let body = submission(&qr_session, &qr_secret, "iPhone", &TestDeviceKey::generate());
    let direct = reply(remote.from(&unpaired(), "submitRemotePairing", body).await);
    assert_eq!(direct["kind"], "qr");
    let after_qr = remote.status(false).await;
    assert_eq!(after_qr["clients"][0]["deviceName"], "iPhone");
    assert_eq!(after_qr["pendingRequests"], json!([]));
    assert_eq!(after_qr["recentDirectPairings"][0]["requestId"], direct["requestId"]);
    assert_eq!(after_qr["recentDirectPairings"][0]["origin"], "192.0.2.9");

    // Link: waits, with its code, until the person answers.
    let body = submission(&link_session, &link_secret, "iPad", &TestDeviceKey::generate());
    let waiting = reply(remote.from(&unpaired(), "submitRemotePairing", body).await);
    assert_eq!(waiting["kind"], "link");
    let after_link = remote.status(false).await;
    assert_eq!(after_link["clients"].as_array().unwrap().len(), 1);
    assert_eq!(after_link["pendingRequests"].as_array().unwrap().len(), 1);
    assert_eq!(after_link["pendingRequests"][0]["kind"], "link");

    let code = waiting["confirmationCode"].as_str().unwrap();
    let wrong = if code == "000000" { "000001" } else { "000000" };
    let decision = |code: &str| json!({ "requestId": waiting["requestId"], "decision": "allow", "code": code });
    let mismatch = refused(remote.local("decideRemotePairing", decision(wrong)).await);
    assert_eq!(mismatch.detail_value("reason"), Some("pairing_code_mismatch"));
    assert_eq!(remote.status(false).await["clients"].as_array().unwrap().len(), 1);
    let allowed = reply(remote.local("decideRemotePairing", decision(code)).await);
    assert_eq!(allowed["clients"].as_array().unwrap().len(), 2);
}

#[tokio::test]
async fn forgetting_a_device_that_paired_by_qr_drops_its_notice() {
    let remote = Remote::enabled().await;
    remote.pair_by_qr(&TestDeviceKey::generate()).await;
    let revocation = json!({ "clientId": remote.client().client_id });
    let status = reply(remote.local("revokeRemoteClient", revocation).await);
    assert_eq!(status["recentDirectPairings"], json!([]));
}

#[tokio::test]
async fn opening_a_window_needs_remote_access_on() {
    let remote = Remote::new();
    refused(remote.local("startRemotePairingSession", json!({ "kind": "link" })).await);
}

#[tokio::test]
async fn an_older_mobile_can_still_submit_and_read_qr_and_link_requests() {
    let remote = Remote::enabled().await;
    for (kind, state) in [(RemotePairingSecretKind::Qr, "allowed"), (RemotePairingSecretKind::Link, "pending")] {
        let (session, secret) = remote.window(kind).await;
        let body = submission(&session, &secret, "Tablet", &TestDeviceKey::generate());
        let ticket = reply(remote.request_as_older_mobile("submitRemotePairing", body).await);
        assert_eq!(ticket["kind"], kind.as_str());
        assert_eq!(ticket["metadata"]["protocolVersion"], json!({ "major": 0, "minor": 11 }));
        let read = json!({ "requestId": ticket["requestId"] });
        let outcome = reply(remote.request_as_older_mobile("readRemotePairing", read).await);
        assert_eq!(outcome["state"], state);
        assert_eq!(outcome["metadata"]["protocolVersion"], json!({ "major": 0, "minor": 11 }));
        for field in ["codeVerified", "attemptsExhausted", "attempt", "proof"] {
            assert!(outcome.get(field).is_none(), "{field}");
        }
    }
    remote.daemon.application.begin_shutdown().await;
}

fn nearby_submission(key: &TestDeviceKey) -> Value {
    json!({
        "deviceName": "iPhone de Ada",
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(key),
        "codeProof": trail_pairing_proof::NAME,
    })
}

#[tokio::test]
async fn a_device_that_would_send_or_compare_the_digits_is_told_to_update_before_any_prompt() {
    let remote = Remote::enabled().await;
    remote.status(true).await;
    let current = nearby_submission(&TestDeviceKey::generate());
    let mut older = current.clone();
    older.as_object_mut().unwrap().remove("codeProof");
    let mut digits = older.clone();
    digits["codeEntry"] = json!(true);
    let mut other = current.clone();
    other["codeProof"] = json!("another-proof");
    let mut refusals = Vec::new();
    for body in [older, digits, other] {
        refusals.push(refused(remote.from(&unpaired(), "submitNearbyPairing", body).await));
    }
    refusals.push(refused(remote.request_as_older_mobile("submitNearbyPairing", current).await));
    for error in refusals {
        assert_eq!(error.detail_value("reason"), Some("pairing_nearby_unsupported"));
    }
    assert_eq!(remote.status(false).await["pendingRequests"], json!([]));
}

#[tokio::test]
async fn nearby_pairing_proves_the_code_and_shows_it_only_to_the_approver() {
    let remote = Remote::enabled().await;
    // The Desktop reads the status as an approver.
    let status = remote.status(true).await;
    assert_eq!(status["nearbyPairing"]["accepting"], true);
    let authority = TrailRemotePairingKey::bytes(status["fingerprint"].as_str().unwrap()).unwrap().try_into().unwrap();
    let key = TestDeviceKey::generate();
    let ticket = reply(remote.from(&unpaired(), "submitNearbyPairing", nearby_submission(&key)).await);
    assert_eq!(ticket["codeProof"], trail_pairing_proof::NAME);
    assert_eq!(ticket["macName"], "Test Mac");
    assert_eq!(ticket["daemonId"], status["daemonId"]);
    let id = ticket["requestId"].as_str().unwrap();
    let read = json!({ "requestId": id });
    let cancel = json!({ "requestId": id, "operation": "cancel" });
    for (operation, body) in [("readRemotePairing", read.clone()), ("updateNearbyPairing", cancel.clone())] {
        let error = refused(remote.request_as_older_mobile(operation, body).await);
        assert_eq!(error.detail_value("reason"), Some("pairing_nearby_unsupported"), "{operation}");
    }

    let listed = remote.status(false).await;
    let pending = &listed["pendingRequests"][0];
    assert_eq!(pending["kind"], "nearby");
    assert_eq!(pending["origin"], "192.0.2.9");
    assert_eq!(pending["confirmationCode"], "");
    assert_eq!(pending["codeVerified"], false);
    let desktop = remote.status(true).await;
    let code = desktop["pendingRequests"][0]["confirmationCode"].as_str().unwrap();
    assert_eq!(code.len(), 6);

    let update = "updateNearbyPairing";
    let begin = |entry: &str| {
        let (attempt, message) = DeviceAttempt::start(entry).unwrap();
        (attempt, json!({ "operation": "begin", "requestId": id, "proof": STANDARD.encode(message) }))
    };
    let decision = json!({ "requestId": id, "decision": "allow" });
    refused(remote.local(update, begin(code).1).await);
    let early = refused(remote.from(&unpaired(), update, begin(code).1).await);
    assert_eq!(early.detail_value("reason"), Some("pairing_code_not_ready"));
    reply(remote.local("markRemotePairingShown", read.clone()).await);
    refused(remote.local("decideRemotePairing", decision.clone()).await);

    // A wrong entry: the device sees that the Mac knows other digits and says so.
    let wrong = if code == "000000" { "000001" } else { "000000" };
    let (attempt, body) = begin(wrong);
    let begun = reply(remote.from(&unpaired(), update, body).await);
    let answer = STANDARD.decode(begun["proof"].as_str().unwrap()).unwrap();
    assert_eq!(check_answer(attempt, &key, &authority, id, 1, &answer), None);
    let reject = json!({ "operation": "reject", "requestId": id, "attempt": begun["attempt"] });
    let rejected = reply(remote.from(&unpaired(), update, reject).await);
    assert_eq!((&rejected["state"], &rejected["attemptsExhausted"]), (&json!("pending"), &json!(false)));

    let waiting = json!({ "requestId": id, "operation": "wait", "afterShown": false, "afterVerified": false });
    let shown = reply(remote.from(&unpaired(), update, waiting).await);
    assert_eq!((&shown["shown"], &shown["codeVerified"]), (&json!(true), &json!(false)));
    assert!(shown.get("proof").is_none() && shown.get("attempt").is_none());

    let (attempt, body) = begin(code);
    let begun = reply(remote.from(&unpaired(), update, body).await);
    assert_eq!((&begun["attempt"], &begun["codeVerified"]), (&json!(2), &json!(false)));
    let answer = STANDARD.decode(begun["proof"].as_str().unwrap()).unwrap();
    let proof = check_answer(attempt, &key, &authority, id, 2, &answer).unwrap();
    let finish = json!({ "operation": "finish", "requestId": id, "attempt": 2, "proof": STANDARD.encode(proof) });
    let verified = reply(remote.from(&unpaired(), update, finish.clone()).await);
    assert_eq!((&verified["state"], &verified["codeVerified"]), (&json!("pending"), &json!(true)));
    assert!(verified.get("certificate").is_none() && verified.get("proof").is_none());
    assert_eq!(remote.status(true).await["pendingRequests"][0]["confirmationCode"], "");
    refused(remote.from(&unpaired(), update, finish).await);
    let with_code = json!({ "requestId": id, "decision": "allow", "code": code });
    refused(remote.local("decideRemotePairing", with_code).await);
    assert!(remote.service.clients().list().unwrap().is_empty());

    reply(remote.local("decideRemotePairing", decision).await);
    let reconciled = reply(remote.from(&unpaired(), update, cancel).await);
    assert_eq!(reconciled["state"], "allowed");
    assert_eq!(reconciled["codeVerified"], true);
    let done = reply(remote.from(&unpaired(), "readRemotePairing", read).await);
    assert_eq!(done["state"], "allowed");
    assert_eq!(certified_key(&done["certificate"]), key.subject_public_key_info());
}

#[tokio::test]
async fn an_update_takes_exactly_the_fields_of_its_operation_and_never_the_digits() {
    let remote = Remote::enabled().await;
    remote.status(true).await;
    let ticket =
        reply(remote.from(&unpaired(), "submitNearbyPairing", nearby_submission(&TestDeviceKey::generate())).await);
    let id = &ticket["requestId"];
    for body in [
        json!({ "requestId": id, "operation": "begin" }),
        json!({ "requestId": id, "operation": "begin", "proof": "AA==", "attempt": 1 }),
        json!({ "requestId": id, "operation": "begin", "proof": "not base64" }),
        json!({ "requestId": id, "operation": "finish", "proof": "AA==" }),
        json!({ "requestId": id, "operation": "finish", "attempt": -1, "proof": "AA==" }),
        json!({ "requestId": id, "operation": "reject", "attempt": 1, "proof": "AA==" }),
        json!({ "requestId": id, "operation": "status", "attempt": 1 }),
        json!({ "requestId": id, "operation": "verify", "code": "012345" }),
        json!({ "requestId": id, "operation": "begin", "proof": "AA==", "code": "012345" }),
    ] {
        let result = remote.from(&unpaired(), "updateNearbyPairing", body.clone()).await;
        let refused = match &result {
            Err(OperationFailure::RequestMismatch) => true,
            Err(OperationFailure::Trail(error)) => error.code == TrailErrorCode::InvalidArgument,
            _ => false,
        };
        assert!(refused, "{body}: {result:?}");
    }
}

#[tokio::test]
async fn nearby_routes_need_the_remote_listener_and_an_approver() {
    let remote = Remote::enabled().await;
    let body = json!({
        "deviceName": "iPhone",
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(&TestDeviceKey::generate()),
        "codeProof": trail_pairing_proof::NAME,
    });
    // Local listener: refused.
    let local = refused(remote.local("submitNearbyPairing", body.clone()).await);
    assert_eq!(local.code, TrailErrorCode::Forbidden);
    // No approver yet.
    let unattended = refused(remote.from(&unpaired(), "submitNearbyPairing", body).await);
    assert_eq!(unattended.code, TrailErrorCode::Forbidden);
    assert_eq!(unattended.detail_value("reason"), Some("pairing_no_approver"));
}

#[tokio::test]
async fn the_status_never_carries_a_pairing_windows_url() {
    let remote = Remote::enabled().await;
    let session = reply(remote.daemon.serve_bytes("startRemotePairingSession", Vec::new()).await);
    let secret = field(session["pairingURL"].as_str().unwrap(), "k");
    let status = remote.status(true).await;
    assert!(status.get("pairingSession").is_none_or(Value::is_null), "{status}");
    assert!(!status.to_string().contains(&secret));
    // The window itself is open: only its URL stays with whoever opened it.
    assert!(remote.service.pairing().active_session(RemotePairingSecretKind::Qr, remote.service.now()).is_some());
}

#[tokio::test]
async fn without_a_body_the_window_is_the_qrs_and_a_link_window_carries_its_kind() {
    let remote = Remote::enabled().await;
    let qr = reply(remote.daemon.serve_bytes("startRemotePairingSession", Vec::new()).await);
    assert_eq!(qr["kind"], "qr");
    let link = reply(remote.local("startRemotePairingSession", json!({ "kind": "link" })).await);
    assert_eq!(link["kind"], "link");
    assert_ne!(link["sessionId"], qr["sessionId"]);
}

#[tokio::test]
async fn a_paired_device_never_names_a_scenario_run_by_id_and_a_client_on_this_mac_does() {
    let remote = Remote::enabled().await;
    remote.pair_by_qr(&TestDeviceKey::generate()).await;
    let device = paired(remote.client());
    let body = json!({ "runId": "missing-run" });
    let from_device = refused(remote.from(&device, "cancelScenarioRun", body.clone()).await);
    assert_eq!(from_device.code, TrailErrorCode::Forbidden);
    // Past the rule: the Run itself is what is missing.
    let from_mac = refused(remote.local("cancelScenarioRun", body).await);
    assert_eq!(from_mac.code, TrailErrorCode::InvalidArgument);
}

#[tokio::test]
async fn only_the_paired_device_itself_renews_its_certificate_on_the_remote_listener() {
    let remote = Remote::enabled().await;
    let key = TestDeviceKey::generate();
    remote.pair_by_qr(&key).await;
    let device = paired(remote.client());

    // The local listener (Desktop, CLI, MCP) never renews for a device.
    let local = refused(remote.daemon.serve_bytes("renewRemoteClientCertificate", Vec::new()).await);
    assert_eq!(local.code, TrailErrorCode::Forbidden);
    // A device that is not paired has no certificate to renew.
    let stranger = refused(remote.from(&unpaired(), "renewRemoteClientCertificate", json!({})).await);
    assert_eq!(stranger.code, TrailErrorCode::Unauthenticated);

    let renewed = reply(remote.from(&device, "renewRemoteClientCertificate", json!({})).await);
    let der = STANDARD.decode(renewed["certificate"].as_str().unwrap()).unwrap();
    let parts = trail_remote::x509::read_certificate(&der).unwrap();
    assert_eq!(renewed["expiresAt"], trail_wire::wire_date(parts.not_after.into()).as_str());
    assert_eq!(parts.subject_public_key_info, key.subject_public_key_info());

    // Revoked meanwhile: the connection's client is gone and so is its renewal.
    remote.service.revoke(&remote.client().client_id).await.unwrap();
    let revoked = refused(remote.from(&device, "renewRemoteClientCertificate", json!({})).await);
    assert_eq!(revoked.code, TrailErrorCode::Unauthenticated);
}

#[tokio::test]
async fn a_renewal_keeps_the_client_and_its_key_and_expires_later() {
    let remote = Remote::enabled().await;
    let key = TestDeviceKey::generate();
    let paired_at = remote.service.now();
    let (session_id, secret) = remote.window(RemotePairingSecretKind::Qr).await;
    remote
        .service
        .submit_pairing(&session_id, &secret, "iPhone", "iPhone18,1", &key.signing_request("iPhone"), None, paired_at)
        .await
        .unwrap();
    let before = remote.client();
    // A certificate's dates are whole seconds.
    let first_expiry = before.certificate_expires_at().unwrap();
    let lifetime = std::time::Duration::from_secs_f64(trail_remote::DaemonRemoteIdentity::CLIENT_LIFETIME);
    let expected = paired_at + lifetime;
    let apart = expected.duration_since(first_expiry).unwrap_or_else(|error| error.duration());
    assert!(apart < std::time::Duration::from_secs(1), "{apart:?}");

    let later = paired_at + std::time::Duration::from_secs(30 * 24 * 3_600);
    let renewed = remote.service.renew_certificate(&before.client_id, later).await.unwrap();
    let parts = trail_remote::x509::read_certificate(&renewed.der).unwrap();
    assert_eq!(parts.subject_public_key_info, key.subject_public_key_info());
    assert_eq!(parts.subject, trail_remote::x509::common_name(&before.client_id));
    assert_eq!(renewed.expires_at, parts.not_after);
    assert!(renewed.expires_at > first_expiry);

    let after = remote.client();
    assert_eq!(after.client_id, before.client_id);
    assert_eq!(after.key_fingerprint, before.key_fingerprint);
    assert_eq!(after.certificate_der, renewed.der);
    assert_eq!(after.certificate_expires_at(), Some(renewed.expires_at));
}

#[tokio::test]
async fn a_revoked_device_does_not_renew() {
    let remote = Remote::enabled().await;
    remote.pair_by_qr(&TestDeviceKey::generate()).await;
    let client_id = remote.client().client_id;
    remote.service.revoke(&client_id).await.unwrap();
    assert!(remote.service.renew_certificate(&client_id, remote.service.now()).await.is_err());
    assert!(remote.service.clients().list().unwrap().is_empty());
}
