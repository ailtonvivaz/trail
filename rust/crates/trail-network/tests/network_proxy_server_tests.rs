//! The capture proxy end to end: a real client through it to a local origin. Every test owns its
//! proxy, authority, ephemeral ports and fixture.

use std::path::Path;
use std::pin::Pin;
use std::process::Stdio;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;
use tokio::task::{JoinHandle, JoinSet};
use tokio_rustls::{TlsAcceptor, TlsConnector};
use trail_network::{
    NetworkCondition, NetworkConditionProfile, NetworkConditionWaitScheduler, NetworkEvent, NetworkEventKind,
    NetworkFailureKind, NetworkFailureStage, NetworkProxyCertificateAuthority, NetworkProxyEventSink,
    NetworkProxyServer, NetworkProxyServerConfiguration, NetworkProxyServerEndpoint, NetworkTimingPhaseKind,
    NetworkTrafficArtifactRegistry,
};

/// The net under a wait that should be answered by a signal.
const DEADLINE: Duration = Duration::from_secs(60);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Clone)]
struct Collector(Arc<watch::Sender<Vec<NetworkEvent>>>);

impl Collector {
    fn new() -> Self {
        Self(Arc::new(watch::Sender::new(Vec::new())))
    }

    fn sink(&self) -> NetworkProxyEventSink {
        let events = self.0.clone();
        Arc::new(move |event| {
            events.send_modify(|values| values.push(event));
            Box::pin(async {})
        })
    }

    /// Every event so far, once `satisfied` holds for them.
    async fn wait_until(&self, satisfied: impl Fn(&[NetworkEvent]) -> bool) -> Vec<NetworkEvent> {
        let mut values = self.0.subscribe();
        let found = tokio::time::timeout(DEADLINE, values.wait_for(|values| satisfied(values))).await;
        found.expect("the events in time").expect("the collector").clone()
    }

    async fn wait_for_kinds(&self, kinds: &[NetworkEventKind]) -> Vec<NetworkEvent> {
        self.wait_until(|events| kinds.iter().all(|kind| events.iter().any(|event| event.kind == *kind))).await
    }
}

fn kinds(events: &[NetworkEvent]) -> Vec<NetworkEventKind> {
    events.iter().map(|event| event.kind).collect()
}

fn first(events: &[NetworkEvent], kind: NetworkEventKind) -> &NetworkEvent {
    events.iter().find(|event| event.kind == kind).expect("an event of the kind")
}

fn authority() -> Arc<NetworkProxyCertificateAuthority> {
    Arc::new(NetworkProxyCertificateAuthority::new(None, SystemTime::now()).unwrap())
}

fn trusting(certificate: CertificateDer<'static>) -> Arc<ClientConfig> {
    let mut roots = RootCertStore::empty();
    roots.add(certificate).unwrap();
    let provider = Arc::new(trail_remote::crypto_provider());
    let builder = ClientConfig::builder_with_provider(provider).with_safe_default_protocol_versions().unwrap();
    Arc::new(builder.with_root_certificates(roots).with_no_client_auth())
}

// MARK: - The origin

/// A local origin. It answers `"{method} {path} {body length}"`; `/large/{n}` and `/paced/{n}`
/// answer `n` bytes, the second in uneven pieces; `/hold` never answers.
struct Origin {
    port: u16,
    authority: Arc<NetworkProxyCertificateAuthority>,
    accept: JoinHandle<()>,
}

impl Drop for Origin {
    fn drop(&mut self) {
        // Ends the connections with it: they belong to the accept task's set.
        self.accept.abort();
    }
}

impl Origin {
    async fn start(tls: bool) -> Self {
        let authority = authority();
        let acceptor =
            tls.then(|| TlsAcceptor::from(authority.identity("127.0.0.1", SystemTime::now()).unwrap().server_config));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let accept = tokio::spawn(async move {
            let mut connections = JoinSet::new();
            while let Ok((stream, _)) = listener.accept().await {
                let acceptor = acceptor.clone();
                connections.spawn(async move {
                    match acceptor {
                        Some(acceptor) => {
                            if let Ok(stream) = acceptor.accept(stream).await {
                                serve(stream).await;
                            }
                        }
                        None => serve(stream).await,
                    }
                });
            }
        });
        Self { port, authority, accept }
    }

    /// The proxy's trust in this origin.
    fn trust(&self) -> Arc<ClientConfig> {
        trusting(CertificateDer::from(self.authority.root_certificate_der().to_vec()))
    }
}

async fn read_head(stream: &mut (impl AsyncRead + Unpin)) -> Option<String> {
    let mut head = Vec::new();
    let mut byte = [0; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if stream.read(&mut byte).await.ok()? == 0 {
            return None;
        }
        head.push(byte[0]);
    }
    String::from_utf8(head).ok()
}

async fn serve(mut stream: impl AsyncRead + AsyncWrite + Unpin) {
    let Some(head) = read_head(&mut stream).await else { return };
    let mut words = head.split_whitespace();
    let (method, path) = (words.next().unwrap_or_default(), words.next().unwrap_or_default());
    let length = head
        .lines()
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
        .and_then(|(_, value)| value.trim().parse::<usize>().ok())
        .unwrap_or(0);
    let mut body = vec![0; length];
    if stream.read_exact(&mut body).await.is_err() {
        return;
    }
    if path == "/hold" {
        // Stays open until the proxy closes it.
        let mut rest = [0; 1];
        let _closed = stream.read(&mut rest).await;
        return;
    }
    let sized = |prefix: &str| path.strip_prefix(prefix).and_then(|size| size.parse::<usize>().ok());
    let (payload, content_type, piece) = if let Some(size) = sized("/large/") {
        (vec![0x5A; size], "image/png", 16_384)
    } else if let Some(size) = sized("/paced/") {
        (vec![0x5A; size], "image/png", 7_321)
    } else {
        (format!("{method} {path} {length}").into_bytes(), "text/plain", 16_384)
    };
    let answer = format!(
        "HTTP/1.1 200 OK\r\ncontent-length: {}\r\ncontent-type: {content_type}\r\nconnection: close\r\n\r\n",
        payload.len()
    );
    if stream.write_all(answer.as_bytes()).await.is_err() {
        return;
    }
    for piece in payload.chunks(piece) {
        if stream.write_all(piece).await.is_err() || stream.flush().await.is_err() {
            return;
        }
        if path.starts_with("/paced/") {
            tokio::task::yield_now().await;
        }
    }
    // The other end may already be gone.
    let _closed = stream.shutdown().await;
}

// MARK: - The app

async fn curl(arguments: &[String], input: &[u8]) -> std::process::Output {
    let mut child = tokio::process::Command::new("curl")
        .args(arguments)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("curl");
    let mut stdin = child.stdin.take().expect("stdin");
    stdin.write_all(input).await.expect("the request body");
    drop(stdin);
    child.wait_with_output().await.expect("curl output")
}

fn curl_arguments(proxy: &NetworkProxyServerEndpoint, url: &str, extra: &[&str]) -> Vec<String> {
    let proxy = format!("http://{}:{}", proxy.host, proxy.port);
    let mut arguments = vec!["--silent", "--max-time", "30", "--noproxy", "", "--proxy", proxy.as_str()];
    arguments.extend_from_slice(extra);
    arguments.push(url);
    arguments.into_iter().map(str::to_owned).collect()
}

/// The body and status of a request through the proxy; `None` when the connection failed.
async fn request(proxy: &NetworkProxyServerEndpoint, url: &str, body: &[u8]) -> Option<(Vec<u8>, u16)> {
    let mut extra = vec![
        "--insecure",
        "--header",
        "content-type: application/octet-stream",
        "--write-out",
        "\ntrail-status:%{http_code}",
    ];
    if body.is_empty() {
        extra.extend(["--request", "GET"]);
    } else {
        extra.extend(["--request", "POST", "--data-binary", "@-"]);
    }
    let output = curl(&curl_arguments(proxy, url, &extra), body).await;
    if !output.status.success() {
        return None;
    }
    let marker = b"\ntrail-status:";
    let at = output.stdout.windows(marker.len()).rposition(|window| window == marker)?;
    let status = std::str::from_utf8(&output.stdout[at + marker.len()..]).ok()?.parse().ok()?;
    Some((output.stdout[..at].to_vec(), status))
}

/// A tunnel through the proxy to `port`, before any TLS.
async fn tunnel(proxy: &NetworkProxyServerEndpoint, port: u16) -> TcpStream {
    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port)).await.unwrap();
    let connect = format!("CONNECT 127.0.0.1:{port} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n");
    stream.write_all(connect.as_bytes()).await.unwrap();
    let head = read_head(&mut stream).await.expect("an answer to CONNECT");
    assert!(head.starts_with("HTTP/1.1 200"), "{head}");
    stream
}

type AppTls = Pin<Box<tokio_rustls::client::TlsStream<TcpStream>>>;

async fn app_tls(proxy: &NetworkProxyServerEndpoint, port: u16) -> AppTls {
    let certificate = CertificateDer::from_pem_slice(proxy.certificate_authority_pem.as_bytes()).unwrap();
    let connector = TlsConnector::from(trusting(certificate));
    let name = ServerName::try_from("127.0.0.1").unwrap();
    Box::pin(connector.connect(name, tunnel(proxy, port).await).await.unwrap())
}

// MARK: - The proxy

fn configuration(events: &Collector) -> NetworkProxyServerConfiguration {
    NetworkProxyServerConfiguration::new(authority(), events.sink())
}

async fn started(configuration: NetworkProxyServerConfiguration) -> (NetworkProxyServer, NetworkProxyServerEndpoint) {
    let proxy = NetworkProxyServer::new(configuration).unwrap();
    let endpoint = proxy.start().await.unwrap();
    (proxy, endpoint)
}

/// A proxy that trusts `origin`.
async fn trusting_proxy(events: &Collector, origin: &Origin) -> (NetworkProxyServer, NetworkProxyServerEndpoint) {
    let mut configuration = configuration(events);
    configuration.upstream_tls = Some(origin.trust());
    started(configuration).await
}

fn condition(down: i64, up: i64, latency: i64) -> NetworkCondition {
    NetworkCondition::new(NetworkConditionProfile::Custom, down, up, latency, 0.0, false).unwrap()
}

#[tokio::test]
async fn start_probe_and_stop_are_idempotent() {
    let events = Collector::new();
    let (proxy, first_endpoint) = started(configuration(&events)).await;
    let second = proxy.start().await.unwrap();
    assert_eq!(first_endpoint, second);
    assert_eq!(first_endpoint.host, "127.0.0.1");
    assert!(first_endpoint.port > 0);
    assert!(first_endpoint.certificate_authority_pem.contains("BEGIN CERTIFICATE"));

    let running = proxy.probe();
    assert!(running.running);
    assert_eq!(running.port, Some(first_endpoint.port));
    assert!(trail_host::OwnPort::contains(first_endpoint.port));

    proxy.stop().await;
    proxy.stop().await;
    assert!(!proxy.probe().running);
}

#[tokio::test]
async fn an_offline_condition_closes_a_captured_flow_and_readback_is_authoritative() {
    let events = Collector::new();
    let (proxy, endpoint) = started(configuration(&events)).await;
    let offline = NetworkCondition::preset(NetworkConditionProfile::Offline).unwrap();
    let applied = proxy.apply_network_condition(offline).unwrap();
    assert_eq!(applied.condition, offline);
    assert_eq!(applied.generation, 1);
    assert_eq!(proxy.current_network_condition().unwrap(), applied);
    assert_eq!(proxy.reconcile_network_condition().unwrap(), applied);

    assert_eq!(request(&endpoint, "http://127.0.0.1:1/offline", b"").await, None);

    let captured = events.wait_for_kinds(&[NetworkEventKind::Request, NetworkEventKind::Error]).await;
    assert_eq!(kinds(&captured), [NetworkEventKind::Request, NetworkEventKind::Error]);
    let failure = first(&captured, NetworkEventKind::Error);
    assert_eq!(failure.failure_stage, Some(NetworkFailureStage::Proxy));
    assert_eq!(failure.failure_kind, Some(NetworkFailureKind::Proxy));
    assert_eq!(failure.error_code.as_deref(), Some("NETWORK_OFFLINE"));

    let cleared = proxy.clear_network_condition().unwrap();
    assert_eq!(cleared.condition, NetworkCondition::UNLIMITED);
    assert_eq!(cleared.generation, 2);
    proxy.stop().await;
}

#[tokio::test]
async fn http_forwarding_emits_request_response_and_timing_and_keeps_the_body() {
    let origin = Origin::start(false).await;
    let events = Collector::new();
    let directory = tempfile::tempdir().unwrap();
    let artifacts = NetworkTrafficArtifactRegistry::new(Path::new(directory.path()));
    let store = artifacts.open_traffic("traffic-proxy-http").unwrap();
    let mut configuration = configuration(&events);
    configuration.artifact_store = Some(store.clone());
    let (proxy, endpoint) = started(configuration).await;

    let url = format!("http://127.0.0.1:{}/plain?q=1", origin.port);
    let (data, status) = request(&endpoint, &url, b"trail-body").await.expect("a response");
    assert_eq!(status, 200);
    assert_eq!(data, b"POST /plain?q=1 10");

    let captured =
        events.wait_for_kinds(&[NetworkEventKind::Request, NetworkEventKind::Response, NetworkEventKind::Timing]).await;
    let sent = first(&captured, NetworkEventKind::Request).body.clone().expect("a request body");
    assert_eq!(sent.byte_count, 10);
    let reference = sent.reference.expect("a stored body");
    assert_eq!(store.read_body(&reference).unwrap(), b"trail-body");
    // Stops first: the store has every accepted event once the pump finished.
    proxy.stop().await;
    let backfill = store.backfill(10).unwrap();
    assert_eq!(kinds(&backfill), [NetworkEventKind::Request, NetworkEventKind::Response, NetworkEventKind::Timing]);
    assert_eq!(backfill[0].body.as_ref().and_then(|body| body.reference.clone()), Some(reference));
}

#[tokio::test]
async fn upload_round_trip_and_download_waits_use_the_injected_scheduler() {
    let origin = Origin::start(false).await;
    let events = Collector::new();
    let waits = Arc::new(Mutex::new(Vec::new()));
    let mut configuration = configuration(&events);
    configuration.wait_scheduler = {
        let waits = waits.clone();
        NetworkConditionWaitScheduler::new(move |nanoseconds| {
            lock(&waits).push(nanoseconds);
            Box::pin(async {})
        })
    };
    let (proxy, endpoint) = started(configuration).await;
    proxy.apply_network_condition(condition(8, 8, 25)).unwrap();

    let url = format!("http://127.0.0.1:{}/paced", origin.port);
    let (_, status) = request(&endpoint, &url, b"0123456789").await.expect("a response");
    assert_eq!(status, 200);

    let captured = events.wait_for_kinds(&[NetworkEventKind::Timing]).await;
    let recorded = lock(&waits).clone();
    assert!(recorded.contains(&25_000_000), "{recorded:?}");
    assert!(recorded.len() >= 3);
    assert!(recorded.iter().all(|wait| *wait > 0));
    let timing = first(&captured, NetworkEventKind::Timing).timing.clone().expect("a timing");
    for kind in [NetworkTimingPhaseKind::Upload, NetworkTimingPhaseKind::Wait, NetworkTimingPhaseKind::Download] {
        assert!(timing.phases.iter().any(|phase| phase.kind == kind), "{kind:?}");
    }
    let wait = timing.phases.iter().find(|phase| phase.kind == NetworkTimingPhaseKind::Wait).expect("a wait");
    assert_eq!(wait.duration_milliseconds, 25.0);
    proxy.stop().await;
}

#[tokio::test]
async fn an_https_connect_is_intercepted_and_forwards_the_decrypted_http() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;

    let url = format!("https://127.0.0.1:{}/secure", origin.port);
    let (data, status) = request(&endpoint, &url, b"").await.expect("a response");
    assert_eq!(status, 200);
    assert_eq!(data, b"GET /secure 0");

    let captured =
        events.wait_for_kinds(&[NetworkEventKind::Request, NetworkEventKind::Response, NetworkEventKind::Timing]).await;
    let sent = first(&captured, NetworkEventKind::Request);
    assert!(sent.url.as_deref().is_some_and(|url| url.starts_with("https://")));
    assert_eq!(first(&captured, NetworkEventKind::Response).status, Some(200));
    proxy.stop().await;
}

/// `count` GETs of a `size`-byte body, in flight together.
async fn whole_responses(endpoint: &NetworkProxyServerEndpoint, url: &str, count: usize, size: usize) {
    let mut requests = JoinSet::new();
    for _ in 0..count {
        let (endpoint, url) = (endpoint.clone(), url.to_owned());
        requests.spawn(async move { request(&endpoint, &url, b"").await.map(|(data, status)| (data.len(), status)) });
    }
    while let Some(answer) = requests.join_next().await {
        assert_eq!(answer.unwrap(), Some((size, 200)));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn large_and_paced_https_responses_reach_the_app_whole() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;
    let size = 1_539_956;

    whole_responses(&endpoint, &format!("https://127.0.0.1:{}/large/{size}", origin.port), 20, size).await;
    whole_responses(&endpoint, &format!("https://127.0.0.1:{}/paced/{size}", origin.port), 40, size).await;

    proxy.stop().await;
}

#[tokio::test]
async fn a_body_paced_by_a_condition_reaches_the_app_whole_the_end_after_it() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;
    proxy.apply_network_condition(condition(8_000, 8_000, 20)).unwrap();
    let size = 300_000;

    let url = format!("https://127.0.0.1:{}/large/{size}", origin.port);
    let answer = request(&endpoint, &url, b"").await.map(|(data, status)| (data.len(), status));

    assert_eq!(answer, Some((size, 200)));
    proxy.stop().await;
}

#[tokio::test]
async fn an_app_hanging_up_before_the_response_cancels_the_request() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;

    let mut app = app_tls(&endpoint, origin.port).await;
    app.write_all(b"GET /hold HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").await.unwrap();
    app.flush().await.unwrap();
    events.wait_for_kinds(&[NetworkEventKind::Request]).await;
    // A plain FIN, with no close_notify.
    drop(app);

    let captured = events.wait_for_kinds(&[NetworkEventKind::Error]).await;
    assert_eq!(first(&captured, NetworkEventKind::Error).failure_kind, Some(NetworkFailureKind::Cancelled));
    proxy.stop().await;
}

#[tokio::test]
async fn an_app_dropping_its_connection_after_a_whole_response_is_not_a_flow_failure() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;

    let mut app = app_tls(&endpoint, origin.port).await;
    app.write_all(b"GET /reset HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").await.unwrap();
    app.flush().await.unwrap();
    let mut answer = Vec::new();
    while !answer.ends_with(b"GET /reset 0") {
        let mut chunk = [0; 1_024];
        let read = app.read(&mut chunk).await.unwrap();
        assert!(read > 0, "the response ended early");
        answer.extend_from_slice(&chunk[..read]);
    }
    drop(app);
    // The marker: a whole request after the drop, by whose end its errors would already be in.
    request(&endpoint, &format!("https://127.0.0.1:{}/marker", origin.port), b"").await.expect("the marker");

    let captured = events
        .wait_until(|events| events.iter().filter(|event| event.kind == NetworkEventKind::Timing).count() >= 2)
        .await;
    assert!(!kinds(&captured).contains(&NetworkEventKind::Error));
    proxy.stop().await;
}

#[tokio::test]
async fn an_app_refusing_the_interception_certificate_shows_as_its_connect_with_a_tls_failure() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = started(configuration(&events)).await;

    // An app pinning certificates trusts another authority. It answers with a TLS alert on every
    // system; curl over Schannel closes without one.
    let connector = TlsConnector::from(origin.trust());
    let name = ServerName::try_from("127.0.0.1").unwrap();
    assert!(connector.connect(name, tunnel(&endpoint, origin.port).await).await.is_err());

    let captured = events.wait_for_kinds(&[NetworkEventKind::Request, NetworkEventKind::Error]).await;
    let connect = first(&captured, NetworkEventKind::Request);
    let failure = first(&captured, NetworkEventKind::Error);
    assert_eq!(connect.method.as_deref(), Some("CONNECT"));
    assert_eq!(connect.url, Some(format!("https://127.0.0.1:{}", origin.port)));
    assert_eq!(failure.flow_id, connect.flow_id);
    assert_eq!(failure.failure_kind, Some(NetworkFailureKind::Tls));
    proxy.stop().await;
}

#[tokio::test]
async fn an_app_closing_in_the_middle_of_the_handshake_shows_as_a_cancelled_connect() {
    let events = Collector::new();
    let (proxy, endpoint) = started(configuration(&events)).await;

    let mut stream = tunnel(&endpoint, 9).await;
    // The start of a TLS record, then nothing.
    stream.write_all(&[0x16, 0x03, 0x01, 0x02, 0x00, 0x01]).await.unwrap();
    stream.shutdown().await.unwrap();

    let captured = events.wait_for_kinds(&[NetworkEventKind::Request, NetworkEventKind::Error]).await;
    assert_eq!(first(&captured, NetworkEventKind::Request).method.as_deref(), Some("CONNECT"));
    assert_eq!(first(&captured, NetworkEventKind::Error).failure_kind, Some(NetworkFailureKind::Cancelled));
    proxy.stop().await;
}

#[tokio::test]
async fn a_tunnel_opened_and_dropped_without_a_request_emits_nothing() {
    let origin = Origin::start(true).await;
    let events = Collector::new();
    let (proxy, endpoint) = trusting_proxy(&events, &origin).await;

    drop(app_tls(&endpoint, origin.port).await);
    request(&endpoint, &format!("https://127.0.0.1:{}/marker", origin.port), b"").await.expect("the marker");

    let captured = events.wait_for_kinds(&[NetworkEventKind::Timing]).await;
    assert!(captured.iter().all(|event| event.flow_id == captured[0].flow_id));
    assert!(!kinds(&captured).contains(&NetworkEventKind::Error));
    proxy.stop().await;
}

#[tokio::test]
async fn a_101_answer_relays_the_bytes_of_both_ends() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let origin = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let head = read_head(&mut stream).await.expect("the upgrade request").to_lowercase();
        assert!(head.starts_with("get /socket http/1.1\r\n"), "{head}");
        assert!(head.contains("\r\nconnection: upgrade\r\n"), "{head}");
        assert!(head.contains("\r\nupgrade: websocket\r\n"), "{head}");
        let answer = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\
                      \r\nserver-ready";
        stream.write_all(answer.as_bytes()).await.unwrap();
        let (mut reader, mut writer) = stream.split();
        // Echoes until the proxy closes.
        let _closed = tokio::io::copy(&mut reader, &mut writer).await;
    });
    let events = Collector::new();
    let (proxy, endpoint) = started(configuration(&events)).await;

    let mut app = TcpStream::connect((endpoint.host.as_str(), endpoint.port)).await.unwrap();
    let upgrade = format!(
        "GET http://127.0.0.1:{port}/socket HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: Upgrade\r\n\
         Upgrade: websocket\r\n\r\n"
    );
    app.write_all(upgrade.as_bytes()).await.unwrap();
    let head = read_head(&mut app).await.expect("an answer");
    assert!(head.contains("101 Switching Protocols"), "{head}");
    app.write_all(b"client-after-upgrade").await.unwrap();
    let mut relayed = vec![0; "server-readyclient-after-upgrade".len()];
    app.read_exact(&mut relayed).await.unwrap();
    assert_eq!(relayed, b"server-readyclient-after-upgrade");

    drop(app);
    proxy.stop().await;
    origin.await.unwrap();
}
