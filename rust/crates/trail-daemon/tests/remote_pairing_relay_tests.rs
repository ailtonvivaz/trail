//! Nearby pairing with another computer between the device and the Mac. It presents its own authority to
//! the device, asks the Mac to pair a key of its own and carries everything else both ways.

use std::sync::Mutex;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::rustls::pki_types::ServerName;
use tokio_rustls::{TlsAcceptor, TlsConnector};
use trail_remote::testing::{TestDeviceKey, tls_client_configuration};
use trail_remote::{DaemonRemoteIdentity, TrailRemotePairingSAS, system_wall_clock};

use crate::remote_support::{Fixture, exchange, version};

const NEARBY: &str = "/v0/remote-nearby-pairings";
const REVEALS: &str = "/v0/remote-nearby-pairing-reveals";
const UPDATES: &str = "/v0/remote-nearby-pairing-updates";

struct Relay {
    identity: DaemonRemoteIdentity,
    listener: TcpListener,
    key: TestDeviceKey,
    /// Every body the device sent.
    seen: Mutex<Vec<String>>,
    _home: tempfile::TempDir,
}

impl Relay {
    async fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let identity =
            DaemonRemoteIdentity::load_or_create(&home.path().join("identity"), system_wall_clock()()).unwrap();
        Self {
            identity,
            listener: TcpListener::bind(("127.0.0.1", 0)).await.unwrap(),
            key: TestDeviceKey::generate(),
            seen: Mutex::default(),
            _home: home,
        }
    }

    /// The device posts `body` to the relay and gets what the Mac answered the relay.
    async fn post(&self, mac: &Fixture, path: &str, body: Value) -> (u16, Value) {
        let (answer, ()) = tokio::join!(self.device_posts(path, body.to_string()), self.carry(mac, path));
        answer
    }

    async fn device_posts(&self, path: &str, body: String) -> (u16, Value) {
        let port = self.listener.local_addr().unwrap().port();
        let trusting = tls_client_configuration(self.identity.authority_certificate_der(), None);
        let stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let name = ServerName::try_from("127.0.0.1").unwrap();
        let stream = TlsConnector::from(trusting).connect(name, stream).await.unwrap();
        let response = exchange(stream, port, &version(), "POST", path, None, Some(&body)).await.unwrap();
        (response.status, response.json())
    }

    async fn carry(&self, mac: &Fixture, path: &str) {
        let (stream, _) = self.listener.accept().await.unwrap();
        let acceptor = TlsAcceptor::from(self.identity.server_tls_configuration().unwrap());
        let mut stream = acceptor.accept(stream).await.unwrap();
        let body = read_body(&mut stream).await;
        self.seen.lock().unwrap().push(body.clone());
        let mut carried: Value = serde_json::from_str(&body).unwrap();
        if path == NEARBY {
            carried["signingRequest"] = json!(STANDARD.encode(self.key.signing_request("iPhone")));
        }
        let answer = mac.send(None, "POST", path, None, Some(&carried.to_string())).await.unwrap();
        let head = format!(
            "HTTP/1.1 {} Answer\r\nX-Trail-Protocol-Version: {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            answer.status,
            version(),
            answer.body.len()
        );
        stream.write_all(format!("{head}{}", answer.body).as_bytes()).await.unwrap();
        stream.shutdown().await.unwrap();
    }

    fn saw(&self, text: &str) -> bool {
        self.seen.lock().unwrap().iter().any(|body| body.contains(text))
    }
}

async fn read_body(stream: &mut (impl AsyncReadExt + Unpin)) -> String {
    let mut data = Vec::new();
    loop {
        let text = String::from_utf8_lossy(&data);
        if let Some((head, body)) = text.split_once("\r\n\r\n") {
            let length = head
                .lines()
                .filter_map(|line| line.split_once(':'))
                .find(|(name, _)| name.eq_ignore_ascii_case("Content-Length"))
                .map_or(0, |(_, value)| value.trim().parse().unwrap());
            if body.len() >= length {
                return body.to_owned();
            }
        }
        let mut buffer = [0u8; 4096];
        let count = stream.read(&mut buffer).await.unwrap();
        assert!(count > 0, "the device closed before its request ended");
        data.extend_from_slice(&buffer[..count]);
    }
}

#[tokio::test]
async fn a_computer_in_the_middle_learns_no_code_and_gets_no_access() {
    let mac = Fixture::new().await;
    mac.enable().await;
    mac.service.note_approver(mac.service.now()).await;
    let relay = Relay::new().await;

    let device = TestDeviceKey::generate();
    let (status, ticket) = relay
        .post(
            &mac,
            NEARBY,
            json!({
                "codeEntry": true,
                "deviceName": "iPhone de Ada",
                "deviceModel": "iPhone18,1",
                "signingRequest": STANDARD.encode(device.signing_request("iPhone")),
            }),
        )
        .await;
    assert_eq!(status, 200, "{ticket}");
    let request_id = ticket["requestId"].as_str().unwrap();
    let nonce = STANDARD.encode(TrailRemotePairingSAS::make_nonce().unwrap());
    let (status, revealed) = relay.post(&mac, REVEALS, json!({ "requestId": request_id, "deviceNonce": nonce })).await;
    assert_eq!(status, 200, "{revealed}");

    // The person reads the code in the Mac's window and enters it on the device.
    mac.service.mark_pairing_shown(request_id, mac.service.now()).await.unwrap();
    let code = mac.service.pairing().request(request_id, mac.service.now()).unwrap().confirmation_code;
    relay.post(&mac, UPDATES, json!({ "requestId": request_id, "operation": "verify", "code": code })).await;

    let verified = mac.service.pairing().request(request_id, mac.service.now()).unwrap().code_verified;
    let allowed = mac.service.decide(request_id, true, None, mac.service.now()).await.is_ok();
    let paired = mac.service.snapshot(mac.service.now()).await.unwrap().clients.len();
    mac.shut_down().await;
    assert_eq!(
        (relay.saw(&code), verified, allowed, paired),
        (false, false, false, 0),
        "(the relay saw the code, the Mac took it as verified, Allow worked, devices paired)"
    );
}
