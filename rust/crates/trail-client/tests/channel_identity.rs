//! What the façade hands a WebSocket channel: the ensured endpoint's credential, the stable client
//! identity, and the one credential refresh after a 401.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::http::StatusCode;
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::lifecycle::{LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::{
    DaemonEndpoint, DaemonStatus, TrailClient, TrailClientConfiguration, TrailClientError,
    TrailClientErrorCode as Code, TrailClientResult,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";

/// One upgrade the fake daemon saw, and the first message of an accepted one.
#[derive(Debug, Clone)]
struct Upgrade {
    token: String,
    first: Value,
}

/// Refuses `expired-token`. It answers a Session acquire and hangs up on everything else.
async fn channel_daemon() -> (String, Arc<Mutex<Vec<Upgrade>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let host = listener.local_addr().unwrap().to_string();
    let upgrades: Arc<Mutex<Vec<Upgrade>>> = Arc::default();
    let log = upgrades.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let log = log.clone();
            tokio::spawn(async move {
                let mut token = String::new();
                let accepted = tokio_tungstenite::accept_hdr_async(stream, |request: &Request, response: Response| {
                    token = request
                        .headers()
                        .get("authorization")
                        .and_then(|value| value.to_str().ok())
                        .unwrap_or_default()
                        .trim_start_matches("Bearer ")
                        .to_owned();
                    if token == "expired-token" {
                        let mut refusal = ErrorResponse::new(None);
                        *refusal.status_mut() = StatusCode::UNAUTHORIZED;
                        return Err(refusal);
                    }
                    Ok(response)
                })
                .await;
                let Ok(mut socket) = accepted else {
                    log.lock().unwrap().push(Upgrade { token, first: Value::Null });
                    return;
                };
                let Some(Ok(message)) = socket.next().await else { return };
                let first: Value = serde_json::from_str(message.to_text().unwrap()).unwrap();
                log.lock().unwrap().push(Upgrade { token, first: first.clone() });
                if first["type"] == "session.acquire" {
                    let acquired = json!({
                        "version": ProtocolVersion::CURRENT,
                        "sequence": 1,
                        "type": "session.acquired",
                        "correlationId": first["requestId"],
                        "session": {
                            "deviceId": DEVICE, "sessionId": "session-hold", "daemonBootId": "boot-one",
                            "generation": 1, "bootIdentity": "device-boot", "state": "ready", "readiness": "ready",
                            "owners": [], "claims": [], "refcount": 1, "health": "healthy",
                            "createdMonotonicNanoseconds": 10, "staleReleaseCount": 0
                        }
                    });
                    socket.send(Message::text(acquired.to_string())).await.unwrap();
                    while let Some(Ok(_)) = socket.next().await {}
                }
            });
        }
    });
    (host, upgrades)
}

struct Lifecycle {
    host: String,
    tokens: Mutex<VecDeque<&'static str>>,
    ensured: Mutex<usize>,
}

#[async_trait]
impl TrailClientDaemonLifecycle for Lifecycle {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Stopped
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        *self.ensured.lock().unwrap() += 1;
        let token = self
            .tokens
            .lock()
            .unwrap()
            .pop_front()
            .ok_or_else(|| TrailClientError::new(Code::Internal, "Unexpected ensure call in test."))?;
        let registry = serde_json::from_value(json!({
            "schemaVersion": 1,
            "protocolVersion": ProtocolVersion::CURRENT,
            "pid": 1,
            "processStartIdentity": "darwin:1:100:1",
            "daemonBootId": "boot-one",
            "baseUrl": format!("http://{}", self.host),
            "canonicalHost": self.host,
            "tokenRelativePath": "credentials/boot.token",
            "createdAt": "2026-08-07T12:00:00Z",
            "readyAt": "2026-08-07T12:00:01Z",
        }))
        .unwrap();
        let endpoint = DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: token.to_owned(),
            daemon_boot_id: "boot-one".to_owned(),
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        };
        Ok(LoadedDaemonState { registry, endpoint, notice: None })
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        Ok(None)
    }
}

fn client(host: String, tokens: &[&'static str], instance: &str) -> (TrailClient, Arc<Lifecycle>) {
    let lifecycle =
        Arc::new(Lifecycle { host, tokens: Mutex::new(tokens.iter().copied().collect()), ensured: Mutex::default() });
    let configuration = TrailClientConfiguration::new(std::env::temp_dir().join("trail-facade-unused"), None);
    (TrailClient::with_lifecycle(configuration, ClientKind::Cli, instance, lifecycle.clone()), lifecycle)
}

#[tokio::test]
async fn a_session_hold_uses_the_same_identity_and_401_refresh_rule() {
    let (host, upgrades) = channel_daemon().await;
    let (client, _) = client(host, &["expired-token", "fresh-token"], "cli-01");

    let hold = client.open_session_hold(DEVICE).await.unwrap();

    let upgrades = upgrades.lock().unwrap().clone();
    assert_eq!(hold.acquired_session.device_id, DEVICE);
    let tokens: Vec<&str> = upgrades.iter().map(|upgrade| upgrade.token.as_str()).collect();
    assert_eq!(tokens, ["expired-token", "fresh-token"]);
    let acquire = &upgrades[1].first;
    assert_eq!(acquire["clientKind"], "cli");
    assert_eq!(acquire["clientInstanceId"], "cli-01");
}

#[tokio::test]
async fn a_screen_stream_forwards_the_ensured_endpoint_and_the_stable_client_identity() {
    let (host, upgrades) = channel_daemon().await;
    let (client, lifecycle) = client(host, &["stream-token"], "cli-stream-01");

    // The daemon hangs up once it has read who is asking.
    assert!(client.open_screen_stream(DEVICE).await.is_err());

    let upgrades = upgrades.lock().unwrap().clone();
    assert_eq!(upgrades[0].token, "stream-token");
    assert_eq!(upgrades[0].first["deviceId"], DEVICE);
    assert_eq!(upgrades[0].first["clientKind"], "cli");
    assert_eq!(upgrades[0].first["clientInstanceId"], "cli-stream-01");
    assert_eq!(*lifecycle.ensured.lock().unwrap(), 1);
}
