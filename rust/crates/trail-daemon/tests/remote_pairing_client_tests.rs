//! A device pairing with the daemon over the remote listener, as it does it: its own key, the
//! authority pinned from the pairing link, the requests on TLS.
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use trail_remote::testing::TestDeviceKey;
use trail_remote::{
    PairingLinkItem, RemotePairingCoordinator, RemotePairingKind, RemotePairingSecretKind, RemotePairingState,
    TrailPairingLinkFormat, TrailRemotePairingSAS,
};

use crate::remote_support;

use remote_support::{Device, Fixture};

const PAIRINGS: &str = "/v0/remote-pairings";
const READS: &str = "/v0/remote-pairing-reads";
const NEARBY: &str = "/v0/remote-nearby-pairings";
const REVEALS: &str = "/v0/remote-nearby-pairing-reveals";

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

/// Submits with the secret of a fresh window of `kind`.
async fn submit(fixture: &Fixture, kind: RemotePairingSecretKind, key: &TestDeviceKey) -> (Value, String) {
    let window = fixture.service.open_pairing_session(kind, fixture.service.now()).await.unwrap();
    assert_eq!(field(&window.url, "fp"), fixture.identity().fingerprint());
    let secret = field(&window.url, "k");
    let body = json!({
        "sessionId": field(&window.url, "s"),
        "secret": secret,
        "deviceName": "Scanner",
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(key),
    });
    (fixture.post(None, PAIRINGS, body).await, secret)
}

/// The certificate of a request the daemon allowed, checked to certify the device's key.
async fn allowed_device(fixture: &Fixture, request_id: &Value, key: TestDeviceKey) -> Device {
    let outcome = fixture.post(None, READS, json!({ "requestId": request_id })).await;
    assert_eq!(outcome["state"], "allowed");
    assert!(outcome["clientId"].is_string());
    let certificate = STANDARD.decode(outcome["certificate"].as_str().unwrap()).unwrap();
    let parts = trail_remote::x509::read_certificate(&certificate).unwrap();
    assert_eq!(parts.subject_public_key_info, key.subject_public_key_info());
    Device { key, certificate }
}

#[tokio::test]
async fn a_link_secret_waits_for_the_code_and_then_pairs() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    let key = TestDeviceKey::generate();
    let (ticket, secret) = submit(&fixture, RemotePairingSecretKind::Link, &key).await;
    assert_eq!(ticket["kind"], "link");
    let code = RemotePairingCoordinator::confirmation_code(&secret, &key.subject_public_key_info());
    assert_eq!(ticket["confirmationCode"], code.as_str());
    // Not paired yet: only pairing is open to it.
    assert_eq!(fixture.status(None, "GET", "/v0/devices").await, 401);

    let request_id = ticket["requestId"].as_str().unwrap();
    fixture.service.decide(request_id, true, Some(&code), fixture.service.now()).await.unwrap();

    let device = allowed_device(&fixture, &ticket["requestId"], key).await;
    assert_eq!(fixture.status(Some(&device), "GET", "/v0/devices").await, 200);
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_qr_secret_pairs_directly_and_the_mac_is_told() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    let key = TestDeviceKey::generate();
    let (ticket, _) = submit(&fixture, RemotePairingSecretKind::Qr, &key).await;
    assert_eq!(ticket["kind"], "qr");

    let device = allowed_device(&fixture, &ticket["requestId"], key).await;
    assert_eq!(fixture.status(Some(&device), "GET", "/v0/devices").await, 200);
    let snapshot = fixture.service.snapshot(fixture.service.now()).await.unwrap();
    let names: Vec<&str> = snapshot.recent_direct_pairings.iter().map(|direct| direct.device_name.as_str()).collect();
    assert_eq!(names, ["Scanner"]);
    assert!(snapshot.pending_requests.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn nearby_pairing_reveals_a_code_both_sides_compute() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    let key = TestDeviceKey::generate();
    let body = json!({
        "deviceName": "iPhone de Ada",
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(&key),
    });
    // Nobody at the Mac can answer yet.
    let unattended = fixture.send(None, "POST", NEARBY, None, Some(&body.to_string())).await.unwrap();
    assert_eq!(unattended.status, 403, "{}", unattended.body);

    fixture.service.note_approver(fixture.service.now()).await;
    let ticket = fixture.post(None, NEARBY, body).await;
    assert_eq!(ticket["macName"], "Test Mac");
    let device_nonce = TrailRemotePairingSAS::make_nonce().unwrap();
    let reveal = json!({ "requestId": ticket["requestId"], "deviceNonce": STANDARD.encode(&device_nonce) });
    let revealed = fixture.post(None, REVEALS, reveal.clone()).await;

    let fingerprint = TrailRemotePairingSAS::bytes(&fixture.identity().fingerprint()).unwrap();
    let key_hash = TrailRemotePairingSAS::key_hash(&key.subject_public_key_info());
    let mac_nonce = STANDARD.decode(revealed["macNonce"].as_str().unwrap()).unwrap();
    let commitment = STANDARD.decode(ticket["commitment"].as_str().unwrap()).unwrap();
    assert!(TrailRemotePairingSAS::verify(&commitment, &fingerprint, &key_hash, &mac_nonce));
    let code = TrailRemotePairingSAS::code(&fingerprint, &key_hash, &device_nonce, &mac_nonce).unwrap();

    let pending = fixture.service.snapshot(fixture.service.now()).await.unwrap().pending_requests;
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].confirmation_code, code);
    assert_eq!(pending[0].kind, RemotePairingKind::Nearby);
    assert_eq!(pending[0].state, RemotePairingState::Pending);

    let request_id = ticket["requestId"].as_str().unwrap();
    fixture.service.decide(request_id, true, Some(&code), fixture.service.now()).await.unwrap();
    allowed_device(&fixture, &ticket["requestId"], key).await;
    let again = fixture.send(None, "POST", REVEALS, None, Some(&reveal.to_string())).await.unwrap();
    assert_eq!(again.status, 403, "{}", again.body);
    fixture.shut_down().await;
}
