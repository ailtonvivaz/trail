//! A daemon with remote access over an empty Runtime: the real TLS listener, on loopback,
//! with the addresses and the network's changes driven by the test.
#![allow(dead_code)]

use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::stream;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;
use tokio_rustls::rustls::pki_types::ServerName;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_daemon::boot::{DaemonComposition, RemoteAccess};
use trail_daemon::transport::{RemoteConnectionLimits, RemoteHostTransport, RemoteHostTransportOptions};
use trail_daemon_application::DaemonApplicationConfiguration;
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_remote::testing::{TestDeviceKey, tls_client_configuration};
use trail_remote::{
    DaemonRemoteIdentity, RemoteAccessService, RemoteAccessServiceOptions, RemoteClientRecord, RemoteClientStore,
    RemoteListenAddress, RemoteListenerControlling,
};

pub struct Settings {
    pub limits: RemoteConnectionLimits,
    pub clock: SharedClock,
    pub addresses: Vec<RemoteListenAddress>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            limits: RemoteConnectionLimits::default(),
            clock: ContinuousRuntimeClock::shared(),
            addresses: vec![RemoteListenAddress::new("127.0.0.1", None)],
        }
    }
}

pub struct Fixture {
    pub composition: DaemonComposition,
    pub service: Arc<RemoteAccessService>,
    pub listener: Arc<RemoteHostTransport>,
    /// What the listener is told the Mac's addresses are, read at each reconcile.
    pub addresses: Arc<Mutex<Vec<RemoteListenAddress>>>,
    pub port: u16,
    home: tempfile::TempDir,
}

/// A port that was free, with the one after it, below the system's ephemeral range. Tests run in
/// parallel, so each call of the process gets its own pair.
pub fn free_port() -> u16 {
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let base = 42_000 + u16::try_from(std::process::id() % 1_000).unwrap() * 4;
    loop {
        let port = base + NEXT.fetch_add(3, Ordering::Relaxed);
        assert!(port < 49_000, "no free listen port");
        let free = |port| std::net::TcpListener::bind(("127.0.0.1", port)).is_ok();
        if free(port) && free(port + 1) {
            return port;
        }
    }
}

impl Fixture {
    pub async fn new() -> Self {
        Self::with(Settings::default()).await
    }

    pub async fn with(settings: Settings) -> Self {
        Self::configured(settings, |_, _| {}).await
    }

    pub async fn configured(
        settings: Settings,
        configure: impl FnOnce(&mut RemoteHostTransportOptions, &mut DaemonRuntimeServiceConfiguration),
    ) -> Self {
        let port = free_port();
        let home = tempfile::tempdir().unwrap();
        let addresses = Arc::new(Mutex::new(settings.addresses));
        let chosen = addresses.clone();
        let mut options = RemoteHostTransportOptions::new(settings.clock);
        options.announces = false;
        options.service_name = "Test Mac".to_owned();
        options.limits = settings.limits;
        options.listen_addresses = Arc::new(move || chosen.lock().unwrap().clone());
        options.network_changes = Arc::new(|| Box::pin(stream::pending()));
        let mut runtime = DaemonRuntimeServiceConfiguration::new("daemon-remote-boot", Vec::new());
        configure(&mut options, &mut runtime);
        let listener = RemoteHostTransport::new(options);

        let controlling: Arc<dyn RemoteListenerControlling> = listener.clone();
        let mut options = RemoteAccessServiceOptions::new(home.path().join("runtime/remote-access"), Some(controlling));
        options.mac_name = "Test Mac".to_owned();
        options.port = i64::from(port);
        // No multicast lookup in tests: a LAN-looking origin would wait out its timeout.
        options.name_resolver = Arc::new(|_, _| Box::pin(async { None }));
        let service = Arc::new(RemoteAccessService::new(options));

        let runtime = DaemonRuntimeService::new(runtime).unwrap();
        let configuration =
            DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
        let remote = RemoteAccess { service: service.clone(), listener: listener.clone() };
        let composition = DaemonComposition::assemble_with_remote(configuration, None, Some(remote), Vec::new()).await;
        Self { composition, service, listener, addresses, port, home }
    }

    pub async fn enable(&self) {
        let snapshot = self.service.set_enabled(true).await.unwrap();
        assert!(snapshot.enabled);
    }

    pub async fn shut_down(&self) {
        self.listener.stop().await;
    }

    /// The identity the service keeps, as a device that pinned it would read it.
    pub fn identity(&self) -> DaemonRemoteIdentity {
        DaemonRemoteIdentity::load_or_create(
            &self.service.directory().join(DaemonRemoteIdentity::DIRECTORY_NAME),
            self.service.now(),
        )
        .unwrap()
    }

    /// A paired device with its own key and a certificate from the daemon's authority.
    pub fn pair_directly(&self, client_id: &str) -> Device {
        let key = TestDeviceKey::generate();
        let certificate = self
            .identity()
            .issue_client_certificate(&key.signing_request("iPhone"), client_id, self.service.now())
            .unwrap();
        self.service
            .clients()
            .add(RemoteClientRecord {
                client_id: client_id.to_owned(),
                device_name: "iPhone".to_owned(),
                device_model: "iPhone18,1".to_owned(),
                key_fingerprint: RemoteClientStore::key_fingerprint(&key.subject_public_key_info()),
                certificate_der: certificate.der.clone(),
                paired_at: self.service.now(),
                last_seen_at: None,
            })
            .unwrap();
        Device { key, certificate: certificate.der }
    }

    /// A TLS connection that pins the daemon's authority and presents `device`'s certificate.
    pub async fn connect(&self, device: Option<&Device>) -> std::io::Result<TlsStream<TcpStream>> {
        let identity = self.identity();
        let client = device.map(|device| (device.certificate.as_slice(), &device.key));
        let configuration = tls_client_configuration(identity.authority_certificate_der(), client);
        let stream = TcpStream::connect(("127.0.0.1", self.port)).await?;
        TlsConnector::from(configuration).connect(ServerName::try_from("127.0.0.1").unwrap(), stream).await
    }

    /// One request on a connection of its own.
    pub async fn send(
        &self,
        device: Option<&Device>,
        method: &str,
        path: &str,
        origin: Option<&str>,
        body: Option<&str>,
    ) -> std::io::Result<Response> {
        self.send_speaking(&version(), device, method, path, origin, body).await
    }

    /// [`Self::send`] asking for protocol `version`.
    pub async fn send_speaking(
        &self,
        version: &str,
        device: Option<&Device>,
        method: &str,
        path: &str,
        origin: Option<&str>,
        body: Option<&str>,
    ) -> std::io::Result<Response> {
        let stream = self.connect(device).await?;
        exchange(stream, self.port, version, method, path, origin, body).await
    }

    pub async fn status(&self, device: Option<&Device>, method: &str, path: &str) -> u16 {
        self.send(device, method, path, None, None).await.unwrap().status
    }

    /// The JSON a `POST` answered with status 200.
    pub async fn post(&self, device: Option<&Device>, path: &str, body: Value) -> Value {
        let response = self.send(device, "POST", path, None, Some(&body.to_string())).await.unwrap();
        assert_eq!(response.status, 200, "{path}: {}", response.body);
        response.json()
    }
}

pub struct Device {
    pub key: TestDeviceKey,
    pub certificate: Vec<u8>,
}

#[derive(Debug)]
pub struct Response {
    pub status: u16,
    /// `X-Trail-Protocol-Version`, absent when the listener answered before the daemon did.
    pub version: Option<String>,
    pub body: String,
}

impl Response {
    pub fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap_or_else(|_| json!({ "unreadable": self.body }))
    }
}

pub fn version() -> String {
    let version = trail_api::ProtocolVersion::CURRENT;
    format!("{}.{}", version.major, version.minor)
}

/// One request on `stream`, to whoever listens on `port`.
pub async fn exchange(
    mut stream: TlsStream<TcpStream>,
    port: u16,
    version: &str,
    method: &str,
    path: &str,
    origin: Option<&str>,
    body: Option<&str>,
) -> std::io::Result<Response> {
    let mut head = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Trail-Protocol-Version: {version}\r\nConnection: close\r\n"
    );
    if let Some(origin) = origin {
        head.push_str(&format!("Origin: {origin}\r\n"));
    }
    if let Some(body) = body {
        head.push_str(&format!("Content-Type: application/json\r\nContent-Length: {}\r\n", body.len()));
    }
    head.push_str("\r\n");
    head.push_str(body.unwrap_or_default());
    // A body over the limit is answered before it is all written: the answer is what counts.
    let written = stream.write_all(head.as_bytes()).await;
    match read_response(&mut stream).await {
        Some(response) => Ok(response),
        None => Err(written.err().unwrap_or_else(|| std::io::ErrorKind::UnexpectedEof.into())),
    }
}

/// Everything the daemon sends until it closes the connection, which it may do without a TLS
/// goodbye; `None` when that is no HTTP response.
async fn read_response(stream: &mut TlsStream<TcpStream>) -> Option<Response> {
    let mut data = Vec::new();
    let mut buffer = [0u8; 4096];
    let reading = async {
        loop {
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => break,
                Ok(count) => data.extend_from_slice(&buffer[..count]),
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(20), reading).await.expect("the daemon closes the connection");
    let text = String::from_utf8_lossy(&data).into_owned();
    let (head, body) = text.split_once("\r\n\r\n")?;
    let status = head.split(' ').nth(1)?.parse().ok()?;
    let version = head
        .lines()
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("X-Trail-Protocol-Version"))
        .map(|(_, value)| value.trim().to_owned());
    Some(Response { status, version, body: body.to_owned() })
}

/// Whether the other end closed the connection, after whatever it still had to send.
pub async fn closed(stream: &mut (impl tokio::io::AsyncRead + Unpin), within: Duration) -> bool {
    let mut buffer = [0u8; 1024];
    let reading = async {
        loop {
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
        }
    };
    tokio::time::timeout(within, reading).await.is_ok()
}

/// Waits for a state the listener reaches on its own, such as a connection's place coming back.
pub async fn eventually(condition: impl Fn() -> bool) -> bool {
    for _ in 0..200 {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    condition()
}
