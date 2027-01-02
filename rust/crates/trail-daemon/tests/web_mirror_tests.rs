//! The web mirror's listener: what its policy admits, and the page and channels over real sockets.

use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use trail_base::{ChangeSignal, ContinuousRuntimeClock};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::WebMirrorRequestSecurityPolicy;
use trail_daemon::transport::WebMirrorHostTransport;
use trail_daemon_services::{
    DaemonCaptureExport, DaemonCaptureExports, DaemonCaptureStore, WEB_MIRROR_PORT_IN_USE_REASON, WebMirrorListening,
};

use crate::support;

const HOST: &str = "127.0.0.1:7413";
const ORIGIN: &str = "http://127.0.0.1:7413";

fn refusal(host: &str, origin: Option<&str>, operation: Option<&str>, path: &str) -> Option<String> {
    let error = WebMirrorRequestSecurityPolicy::new(7413).validate(Some(host), origin, operation, path).err()?;
    Some(error.detail_value("reason").unwrap().to_owned())
}

#[test]
fn the_page_runs_what_the_mirror_uses_and_nothing_else() {
    for operation in WebMirrorRequestSecurityPolicy::PAGE_OPERATIONS {
        assert_eq!(refusal(HOST, Some(ORIGIN), Some(operation), ""), None, "{operation}");
    }
    for path in ["/v0/observations", "/v0/screen-streams"] {
        assert_eq!(refusal(HOST, Some(ORIGIN), None, path), None, "{path}");
    }
    for operation in [
        "shutdownDaemon",
        "changeWebMirror",
        "getWebMirror",
        "installApplication",
        "deleteDevice",
        "startScenarioRun",
        "startPlatformSetup",
        "removePlatformComponent",
    ] {
        let refused = refusal(HOST, Some(ORIGIN), Some(operation), "");
        assert_eq!(refused.as_deref(), Some("web_mirror_operation_forbidden"), "{operation}");
    }
    let refused = refusal(HOST, Some(ORIGIN), None, "/v0/network-events");
    assert_eq!(refused.as_deref(), Some("web_mirror_operation_forbidden"));
}

#[test]
fn another_site_and_another_name_for_the_address_are_refused() {
    for origin in
        [None, Some("null"), Some("http://example.com"), Some("http://localhost:7413"), Some("http://127.0.0.1:7411")]
    {
        let refused = refusal(HOST, origin, Some("startDevice"), "");
        assert_eq!(refused.as_deref(), Some("web_mirror_origin_forbidden"), "{origin:?}");
        let refused = refusal(HOST, origin, None, "/v0/screen-streams");
        assert_eq!(refused.as_deref(), Some("web_mirror_origin_forbidden"), "{origin:?}");
    }
    for host in ["example.com", "example.com:7413", "localhost:7413", "127.0.0.1", "127.0.0.1:7411"] {
        let refused = refusal(host, Some(ORIGIN), Some("startDevice"), "");
        assert_eq!(refused.as_deref(), Some("web_mirror_host_forbidden"), "{host}");
    }
    // A plain GET from the page carries no origin; another site's does.
    assert_eq!(refusal(HOST, None, Some("listDevices"), ""), None);
    let refused = refusal(HOST, Some("http://example.com"), Some("listDevices"), "");
    assert_eq!(refused.as_deref(), Some("web_mirror_origin_forbidden"));
}

struct Page {
    port: u16,
    composition: DaemonComposition,
    home: tempfile::TempDir,
}

/// A daemon with its mirror page on, at the first free port.
async fn page() -> Page {
    let home = tempfile::tempdir().unwrap();
    let composition = support::bare_composition("web-mirror", home.path(), ContinuousRuntimeClock::shared()).await;
    let port = composition.application.web_mirror().set_enabled(true).await.unwrap().port;
    assert!(trail_host::OwnPort::contains(port));
    Page { port, composition, home }
}

impl Page {
    fn origin(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    /// The status line and headers, and the body.
    async fn send(&self, method: &str, path: &str, headers: &[(&str, &str)], body: &str) -> (String, String) {
        let mut request = format!("{method} {path} HTTP/1.1\r\nConnection: close\r\n");
        if !headers.iter().any(|(name, _)| *name == "Host") {
            request.push_str(&format!("Host: 127.0.0.1:{}\r\n", self.port));
        }
        for (name, value) in headers {
            request.push_str(&format!("{name}: {value}\r\n"));
        }
        if method == "POST" {
            request.push_str(&format!("Content-Type: application/json\r\nContent-Length: {}\r\n", body.len()));
        }
        request.push_str(&format!("\r\n{body}"));
        let mut stream = TcpStream::connect(("127.0.0.1", self.port)).await.unwrap();
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut answer = Vec::new();
        tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut answer)).await.unwrap().unwrap();
        let (head, body) = String::from_utf8(answer)
            .unwrap()
            .split_once("\r\n\r\n")
            .map(|(a, b)| (a.to_lowercase(), b.to_owned()))
            .unwrap();
        (head, body)
    }
}

#[tokio::test]
async fn the_page_and_every_file_it_names_are_served_and_may_load_only_themselves() {
    let page = page().await;
    let (head, body) = page.send("GET", "/", &[], "").await;
    assert!(head.starts_with("http/1.1 200 ok"), "{head}");
    for header in [
        "content-type: text/html; charset=utf-8",
        "content-security-policy: default-src 'none'; script-src 'self'; style-src 'self';",
        "x-content-type-options: nosniff",
        "cross-origin-resource-policy: same-origin",
    ] {
        assert!(head.contains(header), "{header} in {head}");
    }
    assert!(!body.contains("style=\"") && !body.contains("<script>"), "the policy blocks inline code");

    let mut pending = vec!["/main.js".to_owned(), "/style.css".to_owned(), "/trail-icons.svg".to_owned()];
    let mut seen = HashSet::new();
    while let Some(path) = pending.pop() {
        if !seen.insert(path.clone()) {
            continue;
        }
        let (head, body) = page.send("GET", &path, &[], "").await;
        assert!(head.starts_with("http/1.1 200 ok"), "{path}: {head}");
        if path == "/trail-icons.svg" {
            assert!(head.contains("content-type: image/svg+xml"), "{head}");
            for name in ["iphone-disc", "android-phone-disc"] {
                assert!(body.contains(&format!(r#"<symbol id="{name}""#)), "missing {name}");
            }
        }
        pending.extend(body.split("from './").skip(1).map(|rest| format!("/{}", rest.split('\'').next().unwrap())));
    }
    assert!(seen.contains("/video.js"), "{seen:?}");

    let (head, _) = page.send("GET", "/", &[("Host", &format!("localhost:{}", page.port))], "").await;
    assert!(head.starts_with("http/1.1 307"), "{head}");
    assert!(head.contains(&format!("location: {}/", page.origin())), "{head}");
    let (head, body) = page.send("GET", "/", &[("Host", "example.com")], "").await;
    assert!(head.starts_with("http/1.1 403") && body.is_empty(), "{head}");
}

#[tokio::test]
async fn requests_need_the_pages_origin_and_no_token() {
    let page = page().await;
    let origin = page.origin();
    let body = r#"{"deviceId":"ios-simulator:missing"}"#;
    let (head, answer) = page.send("POST", "/v0/device-starts", &[("Origin", &origin)], body).await;
    // Admitted: what fails is the device, not the request.
    assert!(!head.contains(" 401 ") && !head.contains(" 403 "), "{head}");
    assert_eq!(serde_json::from_str::<Value>(&answer).unwrap()["error"]["code"], "device_not_found");

    for headers in [&[][..], &[("Origin", "http://example.com")]] {
        let (head, _) = page.send("POST", "/v0/device-starts", headers, body).await;
        assert!(head.starts_with("http/1.1 403"), "{headers:?}: {head}");
    }
    let (head, _) = page.send("POST", "/v0/daemon/shutdown", &[("Origin", &origin)], "").await;
    assert!(head.starts_with("http/1.1 403"), "{head}");
}

#[tokio::test]
async fn a_finished_export_downloads_whole_and_nothing_else_does() {
    let page = page().await;
    let package = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Tests/Fixtures/trailcapture/v1/image.trailcapture")
        .canonicalize()
        .unwrap();
    let (capture, _) = page.composition.application.import_capture(&package).unwrap();
    let capture_id = capture.manifest.id.clone();
    let store = DaemonCaptureStore::new(page.home.path().join("captures"), page.home.path().join("capture-exports"));
    let mut exports = DaemonCaptureExports::new(store, ChangeSignal::new(), ContinuousRuntimeClock::shared());
    let export_id = "5f0c7d3e-3b8a-4a52-9a53-0d6f3c1e2b4a";
    let job = exports.begin(&capture, Some(export_id)).unwrap();
    let address = format!("/captures/{capture_id}/{export_id}");
    let (head, _) = page.send("GET", &address, &[], "").await;
    assert!(head.starts_with("http/1.1 404"), "not finished: {head}");

    // More than one piece of a streamed body.
    let picture = "Trail ".repeat(50_000);
    let file = job.folder.join("Café 1.png");
    std::fs::write(&file, &picture).unwrap();
    let result = DaemonCaptureExport {
        capture_id: capture_id.clone(),
        kind: capture.manifest.kind,
        file,
        width: 1,
        height: 1,
        byte_count: picture.len() as u64,
        codec: None,
        duration_nanoseconds: None,
        frames: None,
        captions: false,
        export_id: Some(export_id.to_owned()),
    };
    exports.finish(&job, Some(result), false).unwrap();

    let (head, body) = page.send("GET", &address, &[], "").await;
    assert!(head.starts_with("http/1.1 200 ok"), "{head}");
    assert!(body == picture, "{} of {} bytes", body.len(), picture.len());
    for header in [
        format!("content-length: {}", picture.len()),
        "content-type: image/png".to_owned(),
        "content-disposition: attachment; filename=\"trail.png\"; filename*=utf-8''caf%c3%a9%201%2epng".to_owned(),
        "cross-origin-resource-policy: same-origin".to_owned(),
    ] {
        assert!(head.contains(&header), "{header} in {head}");
    }

    let (head, body) = page.send("GET", &address, &[("Host", "example.com")], "").await;
    assert!(head.starts_with("http/1.1 403") && body.is_empty(), "{head}");
    let other = "00000000-0000-4000-8000-000000000000";
    for wrong in [format!("/captures/{capture_id}/{other}"), format!("/captures/..%2F..%2Fhome/{export_id}")] {
        let (head, body) = page.send("GET", &wrong, &[], "").await;
        assert!(head.starts_with("http/1.1 404") && body.is_empty(), "{wrong}: {head}");
    }
}

async fn next(
    socket: &mut (impl StreamExt<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin),
) -> Value {
    let message = tokio::time::timeout(Duration::from_secs(10), socket.next()).await.unwrap().unwrap().unwrap();
    serde_json::from_str(message.to_text().unwrap()).unwrap()
}

#[tokio::test]
async fn the_page_follows_only_the_mirrors_topics_and_turning_it_off_closes_it() {
    let page = page().await;
    let connect = |origin: String| async move {
        let mut request = format!("ws://127.0.0.1:{}/v0/observations", page.port).into_client_request().unwrap();
        request.headers_mut().insert("Origin", origin.parse().unwrap());
        let stream = TcpStream::connect(("127.0.0.1", page.port)).await.unwrap();
        tokio_tungstenite::client_async(request, stream).await
    };
    assert!(connect("http://example.com".to_owned()).await.is_err());
    let (mut socket, _) = connect(page.origin()).await.unwrap();

    let welcome = next(&mut socket).await;
    let topics: HashSet<&str> =
        welcome["topics"].as_array().unwrap().iter().map(|topic| topic["name"].as_str().unwrap()).collect();
    let expected: HashSet<&str> = WebMirrorRequestSecurityPolicy::OBSERVATION_TOPICS.iter().copied().collect();
    assert_eq!(topics, expected);

    let subscribe = json!({ "type": "observe.subscribe", "id": "s1", "topic": "devices" });
    socket.send(Message::text(subscribe.to_string())).await.unwrap();
    let state = loop {
        let message = next(&mut socket).await;
        if message.get("value").is_some() {
            break message;
        }
    };
    assert_eq!(state["value"]["devices"], json!([]));

    let off = page.composition.application.web_mirror().set_enabled(false).await.unwrap();
    assert!(!off.listening);
    let closed =
        tokio::time::timeout(Duration::from_secs(10), async { while let Some(Ok(_)) = socket.next().await {} });
    closed.await.expect("the open page is closed");
    assert!(TcpStream::connect(("127.0.0.1", page.port)).await.is_err());
}

#[tokio::test]
async fn the_page_never_opens_on_a_port_an_open_app_instance_may_connect_to() {
    let home = tempfile::tempdir().unwrap();
    let clock = ContinuousRuntimeClock::shared();
    let daemon = support::bare_composition("web-mirror-granted", home.path(), clock.clone()).await;
    let mirror = WebMirrorHostTransport::new(clock);
    mirror.attach(&daemon.application, &daemon.operations, daemon.observation_channel.clone());

    let free = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = free.local_addr().unwrap().port();
    let _granted = trail_host::GrantedPort::grant(port).unwrap();
    drop(free);
    // The reason that makes the service try the next port.
    let refused = mirror.start(port).await.unwrap_err();
    assert_eq!(refused.detail_value("reason"), Some(WEB_MIRROR_PORT_IN_USE_REASON));
    assert!(!mirror.is_listening());
}
