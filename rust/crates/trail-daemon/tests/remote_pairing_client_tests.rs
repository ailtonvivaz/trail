//! A device pairing with the daemon over the remote listener, as it does it: its own key, the
//! authority pinned from the pairing link, the requests on TLS.
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use trail_pairing_proof::DeviceAttempt;
use trail_remote::testing::{TestDeviceKey, check_answer};
use trail_remote::{
    PairingLinkItem, RemotePairingCoordinator, RemotePairingKind, RemotePairingSecretKind, RemotePairingState,
    TrailPairingLinkFormat, TrailRemotePairingKey,
};

use crate::remote_support;

use remote_support::{Device, Fixture};

const PAIRINGS: &str = "/v0/remote-pairings";
const READS: &str = "/v0/remote-pairing-reads";
const NEARBY: &str = "/v0/remote-nearby-pairings";
const UPDATES: &str = "/v0/remote-nearby-pairing-updates";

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
async fn nearby_pairing_proves_the_code_both_ways_before_the_mac_can_allow() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    pair_nearby(&fixture, TestDeviceKey::generate()).await;
    fixture.shut_down().await;
}

async fn pair_nearby(fixture: &Fixture, key: TestDeviceKey) -> Device {
    let body = json!({
        "codeProof": trail_pairing_proof::NAME,
        "deviceName": "iPhone de Ada",
        "deviceModel": "iPhone18,1",
        "signingRequest": signing_request(&key),
    });
    // Nobody at the Mac can answer yet.
    let unattended = fixture.send(None, "POST", NEARBY, None, Some(&body.to_string())).await.unwrap();
    assert_eq!(unattended.status, 403, "{}", unattended.body);

    fixture.service.note_approver(fixture.service.now()).await;
    // An older connection cannot opt into the new flow with a body field alone.
    let old = fixture.send_speaking("0.11", None, "POST", NEARBY, None, Some(&body.to_string())).await.unwrap();
    assert_eq!(old.status, 403);
    assert_eq!(old.version.as_deref(), Some("0.11"));
    assert!(fixture.service.pairing().pending_requests(fixture.service.now()).is_empty());
    let ticket = fixture.post(None, NEARBY, body).await;
    assert_eq!(ticket["macName"], "Test Mac");
    assert_eq!(ticket["codeProof"], trail_pairing_proof::NAME);
    let pending = fixture.service.snapshot(fixture.service.now()).await.unwrap().pending_requests;
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].kind, RemotePairingKind::Nearby);
    assert_eq!(pending[0].state, RemotePairingState::Pending);
    let request_id = ticket["requestId"].as_str().unwrap();
    fixture.service.mark_pairing_shown(request_id, fixture.service.now()).await.unwrap();

    let authority = TrailRemotePairingKey::bytes(&fixture.identity().fingerprint()).unwrap().try_into().unwrap();
    let (attempt, message) = DeviceAttempt::start(&pending[0].confirmation_code).unwrap();
    let begin = json!({ "requestId": request_id, "operation": "begin", "proof": STANDARD.encode(message) });
    let begun = fixture.post(None, UPDATES, begin).await;
    assert_eq!((&begun["attempt"], &begun["codeVerified"]), (&json!(1), &json!(false)));
    let answer = STANDARD.decode(begun["proof"].as_str().unwrap()).unwrap();
    let proof = check_answer(attempt, &key, &authority, request_id, 1, &answer).unwrap();
    let early = fixture.service.decide(request_id, true, None, fixture.service.now()).await;
    assert!(early.is_err());
    let finish =
        json!({ "requestId": request_id, "operation": "finish", "attempt": 1, "proof": STANDARD.encode(proof) });
    let verified = fixture.post(None, UPDATES, finish.clone()).await;
    assert_eq!((&verified["state"], &verified["codeVerified"]), (&json!("pending"), &json!(true)));
    assert!(verified.get("proof").is_none() && verified.get("certificate").is_none());

    fixture.service.decide(request_id, true, None, fixture.service.now()).await.unwrap();
    let paired = allowed_device(fixture, &ticket["requestId"], key).await;
    let again = fixture.send(None, "POST", UPDATES, None, Some(&finish.to_string())).await.unwrap();
    assert_eq!(again.status, 403, "{}", again.body);
    paired
}

mod own_phone {
    use std::sync::Arc;

    use futures_util::SinkExt;
    use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest};
    use trail_base::{ChangeSignal, DeviceId, DeviceNamespace};
    use trail_daemon::observations::{ObservationKey, ObservationOpening};
    use trail_daemon::transport::MobileDeviceEvidence;
    use trail_daemon_runtime::DaemonDeviceCatalogChanges;
    use trail_daemon_services::{FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration};
    use trail_device::{
        DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceOwnershipRegistry, DeviceTransport,
        PhysicalDeviceConnection,
    };
    use trail_session::testing::FakeSessionAdapter;

    use super::*;
    use crate::remote_listener_tls_tests::next_json;

    const OWN: &str = "ios-device:phone-a";
    const OTHER: &str = "ios-device:phone-b";

    fn phone(id: &str, transport: DeviceTransport) -> DeviceDescriptor {
        let mut init = DeviceDescriptorInit::new(
            DeviceId::parse(id).unwrap(),
            "iPhone de Ada",
            "iOS 27",
            DeviceObservedState::Started,
            1,
        );
        init.boot_identity = Some(id.to_owned());
        init.physical_connection =
            Some(PhysicalDeviceConnection::new([transport], transport, "iPhone18,1", None, None).unwrap());
        DeviceDescriptor::new(init).unwrap()
    }

    #[tokio::test]
    async fn the_cabled_client_is_absent_from_its_list_snapshot_and_updates() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/117
        check(DeviceTransport::Usb).await;
    }

    #[tokio::test]
    async fn a_deferred_wifi_client_is_absent_even_while_another_trail_holds_it() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/117
        check(DeviceTransport::Network).await;
    }

    async fn check(transport: DeviceTransport) {
        let folder = tempfile::tempdir().unwrap();
        let registry = |pid: i32| {
            let mut config = FileDeviceOwnershipRegistryConfiguration::new(
                folder.path().join("owners"),
                folder.path().join(pid.to_string()),
            );
            config.process_id = pid;
            config.process_is_alive = Arc::new(|_| true);
            Arc::new(FileDeviceOwnershipRegistry::new(config))
        };
        let (local, foreign) = (registry(101), registry(202));
        let own = phone(OWN, transport);
        let other = phone(OTHER, transport);
        let held = (transport == DeviceTransport::Network).then(|| foreign.acquire(&own.device_id).unwrap());
        let holder = local.foreign_holder(&own.device_id);
        assert_eq!(holder.is_some(), held.is_some());
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-device",
            DeviceNamespace::IosDevice,
            vec![own.clone(), other.clone()],
            None,
            None,
            None,
        ));
        let signal = ChangeSignal::<()>::new();
        let changes = signal.clone();
        let key = TestDeviceKey::generate();
        let hash = TrailRemotePairingKey::hash(&key.subject_public_key_info()).try_into().unwrap();
        let fixture = Fixture::configured(remote_support::Settings::default(), |options, runtime| {
            options.mobile_device = Some(Arc::new(move |udid| {
                Box::pin(async move {
                    let client = udid == "phone-a";
                    Some(match transport {
                        DeviceTransport::Usb => {
                            MobileDeviceEvidence::Usb(trail_remote::RemoteClientRecord::usb_identity(
                                if client { &hash } else { &[1; 32] },
                                &[2; 32],
                            ))
                        }
                        DeviceTransport::Network => {
                            MobileDeviceEvidence::Bonjour(if client { "127.0.0.1" } else { "192.0.2.2" }.to_owned())
                        }
                    })
                })
            }));
            runtime.ownership = local.clone();
            runtime.adapters.push(adapter.clone());
            runtime.device_catalog_changes = DaemonDeviceCatalogChanges::new(move || changes.changes(None));
        })
        .await;
        fixture.enable().await;
        let paired = pair_nearby(&fixture, key).await;
        let rest = fixture.send_speaking("0.5", Some(&paired), "GET", "/v0/devices", None, None).await.unwrap();
        assert_eq!(rest.status, 200);

        let stream = fixture.connect(Some(&paired)).await.unwrap();
        let mut request = format!("ws://127.0.0.1:{}/v0/observations", fixture.port).into_client_request().unwrap();
        request.headers_mut().insert("X-Trail-Protocol-Version", "0.5".parse().unwrap());
        let (mut socket, _) = tokio_tungstenite::client_async(request, stream).await.unwrap();
        assert_eq!(next_json(&mut socket).await["type"], "observe.welcome");
        socket.send(Message::text(r#"{"type":"observe.subscribe","id":"s","topic":"devices"}"#)).await.unwrap();
        let first = next_json(&mut socket).await;
        assert_eq!(first["type"], "observe.subscribed");
        let mut changed = other;
        changed.name = "Renamed".to_owned();
        adapter.set_devices(vec![own.clone(), changed]);
        signal.notify_all();
        let update = next_json(&mut socket).await;
        assert_eq!(update["type"], "observe.state");
        // A local subscriber joins the very same hub after the Mobile update.
        let channel = &fixture.composition.observation_channel;
        let desktop = channel
            .hub
            .subscribe(
                ObservationKey::topic("devices"),
                trail_stream::ObservationTopicClass::State,
                None,
                Box::new(|| panic!("the catalog is already running")),
            )
            .await
            .unwrap();
        let ObservationOpening::Value { body, .. } = &desktop.opening else { panic!("missing snapshot") };
        let catalog: Value = serde_json::from_slice(body).unwrap();
        desktop.close();
        let resume = json!({
            "type": "observe.subscribe", "id": "resumed", "topic": "devices",
            "resume": { "epoch": first["epoch"], "revision": update["revision"] }
        });
        socket.send(Message::text(resume.to_string())).await.unwrap();
        let resumed = next_json(&mut socket).await;
        drop(socket);
        fixture.shut_down().await;
        fixture.composition.application.begin_shutdown().await;
        let rows = catalog["devices"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        let local_row = rows.iter().find(|row| row["deviceId"] == OWN).unwrap();
        assert!(local_row["physicalConnection"].get("networkAddress").is_none());
        if held.is_some() {
            assert_eq!(local_row["displayState"], "inUseByOtherTrail");
            assert!(local_row["holder"].is_object());
        }
        assert_eq!(local.foreign_holder(&own.device_id), holder);
        if let Some(held) = held {
            held.release();
        }
        let ids = |value: &Value| {
            value["devices"].as_array().unwrap().iter().map(|d| d["deviceId"].clone()).collect::<Vec<_>>()
        };
        assert_eq!(
            [ids(&rest.json()), ids(&first["value"]), ids(&update["value"])],
            [vec![json!(OTHER)], vec![json!(OTHER)], vec![json!(OTHER)]]
        );
        assert_eq!(update["value"]["devices"][0]["name"], "Renamed");
        assert_eq!(resumed["value"], update["value"]);
        assert!(update["value"]["devices"][0]["physicalConnection"].get("networkAddress").is_none());
    }
}
