//! The remote listener over TLS: who is admitted, the caps on a request's body, revocation and
//! a port that is taken.
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use trail_base::testing::FakeRuntimeClock;
use trail_daemon::infrastructure::RemoteRequestSecurityPolicy;
use trail_daemon::transport::RemoteConnectionLimits;
use trail_remote::{RemoteAccessService, RemoteAccessServiceOptions, RemoteListenerControlling};

use crate::remote_support;

use remote_support::{Device, Fixture, Settings, version};

#[tokio::test]
async fn off_by_default_and_on_it_needs_a_paired_certificate_and_refuses_origins_and_revoked_clients() {
    let fixture = Fixture::new().await;
    assert!(!fixture.listener.is_listening().await);

    fixture.enable().await;
    assert!(fixture.listener.is_listening().await);
    let paired = fixture.pair_directly("client-tls");

    assert_eq!(fixture.status(None, "GET", "/v0/health").await, 401);
    assert_eq!(fixture.status(Some(&paired), "GET", "/v0/health").await, 200);
    let from_a_browser =
        fixture.send(Some(&paired), "GET", "/v0/health", Some("https://example.com"), None).await.unwrap();
    assert_eq!(from_a_browser.status, 403);
    assert_eq!(fixture.status(Some(&paired), "GET", "/v0/remote-access").await, 403);

    // Unpaired bodies are capped before anything reads them.
    let oversized = json!({ "sessionId": "a".repeat(20_000) }).to_string();
    let capped = fixture.send(None, "POST", "/v0/remote-pairings", None, Some(&oversized)).await.unwrap();
    assert_eq!(capped.status, 413);
    let small = fixture.send(None, "POST", "/v0/remote-pairings", None, Some("{}")).await.unwrap();
    assert_ne!(small.status, 413);

    // Trail Mobile may be older than this Trail: it is answered in the version it asked for.
    let health = async |version: &str| {
        let answer = fixture.send_speaking(version, Some(&paired), "GET", "/v0/health", None, None).await.unwrap();
        (answer.status, answer.version.clone(), answer.json())
    };
    for (version, minor) in [("0.5", 5), ("0.6", 6), ("0.7", 7), ("0.8", 8), ("0.9", 9), ("0.10", 10), ("0.11", 11)] {
        let (status, answered, body) = health(version).await;
        assert_eq!((status, answered.as_deref()), (200, Some(version)));
        assert_eq!(body["metadata"]["protocolVersion"], json!({"major": 0, "minor": minor}));
    }
    for outside in ["0.4", "0.12"] {
        let (_, answered, body) = health(outside).await;
        assert_eq!(answered, Some(version()));
        assert_eq!(body["error"]["code"], "protocol_mismatch");
    }

    fixture.service.revoke("client-tls").await.unwrap();
    assert_eq!(fixture.status(Some(&paired), "GET", "/v0/health").await, 401);
    // It reads the version before the error: in any other it would say "update" instead of
    // "forgotten".
    let (status, answered, _) = health("0.5").await;
    assert_eq!((status, answered.as_deref()), (401, Some("0.5")));

    fixture.service.set_enabled(false).await.unwrap();
    assert!(!fixture.listener.is_listening().await);
    assert!(fixture.send(Some(&paired), "GET", "/v0/health", None, None).await.is_err());
}

#[tokio::test]
async fn a_body_that_does_not_arrive_in_time_is_answered_with_408() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    // Apart from the body's deadline, so that it is the one that runs out.
    let limits =
        RemoteConnectionLimits { first_request_deadline: Duration::from_secs(60), ..RemoteConnectionLimits::default() };
    let deadline = u64::try_from(limits.body_read_deadline.as_nanos()).unwrap();
    let fixture = Fixture::with(Settings { limits, clock: clock.clone(), ..Settings::default() }).await;
    fixture.enable().await;

    let mut stream = fixture.connect(None).await.unwrap();
    let head = format!(
        "POST /v0/remote-pairing-reads HTTP/1.1\r\nHost: x\r\nX-Trail-Protocol-Version: {}\r\n\
         Content-Type: application/json\r\nContent-Length: 32\r\nConnection: close\r\n\r\n{{",
        version()
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    clock.advance_to_sleep_until(deadline).await;
    let mut status = [0u8; 12];
    tokio::time::timeout(Duration::from_secs(10), stream.read_exact(&mut status)).await.unwrap().unwrap();
    assert_eq!(&status, b"HTTP/1.1 408");
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_port_another_process_holds_moves_remote_access_to_the_next_one_and_the_move_is_kept() {
    let fixture = Fixture::new().await;
    let holder = tokio::net::TcpListener::bind(("127.0.0.1", fixture.port)).await.unwrap();

    let snapshot = fixture.service.set_enabled(true).await.unwrap();
    let mut options = RemoteAccessServiceOptions::new(fixture.service.directory(), None);
    options.port = i64::from(fixture.port);
    let reloaded = RemoteAccessService::new(options);
    let saved = reloaded.snapshot(reloaded.now()).await.unwrap().port;
    fixture.shut_down().await;
    drop(holder);

    assert!(snapshot.listening);
    assert_eq!(snapshot.port, i64::from(fixture.port) + 1);
    assert_eq!(saved, i64::from(fixture.port) + 1);
}

#[tokio::test]
async fn a_paired_device_renews_its_certificate_on_the_connection_it_authenticates() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    let paired = fixture.pair_directly("client-tls");

    let renewals = "/v0/remote-client-certificate-renewals";
    assert_eq!(fixture.status(None, "POST", renewals).await, 401);
    let renewed = fixture.send(Some(&paired), "POST", renewals, None, None).await.unwrap();
    assert_eq!(renewed.status, 200, "{}", renewed.body);
    let certificate = STANDARD.decode(renewed.json()["certificate"].as_str().unwrap()).unwrap();
    let renewed_device = Device { key: paired.key, certificate };
    assert_eq!(fixture.status(Some(&renewed_device), "GET", "/v0/health").await, 200);

    fixture.service.revoke("client-tls").await.unwrap();
    assert_eq!(fixture.status(Some(&renewed_device), "POST", renewals).await, 401);
    fixture.shut_down().await;
}

pub(super) async fn next_json<S>(socket: &mut WebSocketStream<S>) -> Value
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    loop {
        let message = tokio::time::timeout(Duration::from_secs(10), socket.next()).await.expect("no message");
        match message.expect("the channel is open").unwrap() {
            Message::Text(text) => return serde_json::from_str(&text).unwrap(),
            Message::Ping(_) | Message::Pong(_) => {}
            other => panic!("unexpected frame {other:?}"),
        }
    }
}

#[tokio::test]
async fn a_paired_devices_channel_offers_the_mirrors_topics_and_closes_when_it_is_revoked() {
    let fixture = Fixture::new().await;
    fixture.enable().await;
    let paired = fixture.pair_directly("client-tls");

    let stream = fixture.connect(Some(&paired)).await.unwrap();
    let mut request = format!("ws://127.0.0.1:{}/v0/observations", fixture.port).into_client_request().unwrap();
    request.headers_mut().insert("X-Trail-Protocol-Version", version().parse().unwrap());
    let (mut socket, response) = tokio_tungstenite::client_async(request, stream).await.unwrap();
    assert_eq!(response.status(), 101);

    let welcome = next_json(&mut socket).await;
    let offered: HashSet<&str> =
        welcome["topics"].as_array().unwrap().iter().filter_map(|topic| topic["name"].as_str()).collect();
    assert_eq!(offered, RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS.iter().copied().collect());

    socket.send(Message::text(r#"{"type":"observe.subscribe","id":"s1","topic":"sessions"}"#)).await.unwrap();
    let refused = next_json(&mut socket).await;
    assert_eq!(refused["type"], json!("observe.unsubscribed"));

    fixture.service.revoke("client-tls").await.unwrap();
    let ended = async {
        while let Some(Ok(message)) = socket.next().await {
            if message.is_close() {
                break;
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(10), ended).await.expect("the channel closes");
    fixture.shut_down().await;
}
