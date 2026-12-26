//! A network sharing service over a listener of the test's own.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_network::{
    NETWORK_SHARING_PORT_IN_USE_REASON, NetworkSharingAnswer, NetworkSharingListening, NetworkSharingRequest,
    NetworkSharingService, NetworkSharingServiceConfiguration,
};

pub const MAC: &str = "192.0.2.1";
pub const PHONE: &str = "192.0.2.20";
pub const OTHER: &str = "192.0.2.30";
pub const IPHONE_AGENT: &str = "Mozilla/5.0 (iPhone)";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Clone)]
pub struct TestClock(Arc<Mutex<SystemTime>>);

impl TestClock {
    pub fn advance(&self, time: Duration) {
        *lock(&self.0) += time;
    }
}

impl Default for TestClock {
    fn default() -> Self {
        Self(Arc::new(Mutex::new(UNIX_EPOCH + Duration::from_secs(1_800_000_000))))
    }
}

type ShouldClose = (Vec<(String, String)>, Vec<(String, String)>);

struct ListenerState {
    addresses: Vec<String>,
    running: bool,
    taken_ports: HashSet<u16>,
    /// The relays asked about, and those the last closing picked.
    relays: ShouldClose,
}

pub struct FakeListener(Mutex<ListenerState>);

impl Default for FakeListener {
    fn default() -> Self {
        Self(Mutex::new(ListenerState {
            addresses: vec![MAC.to_owned()],
            running: false,
            taken_ports: HashSet::new(),
            relays: (Vec::new(), Vec::new()),
        }))
    }
}

impl FakeListener {
    pub fn take(&self, port: u16) {
        lock(&self.0).taken_ports.insert(port);
    }

    pub fn move_to(&self, addresses: &[&str]) {
        lock(&self.0).addresses = addresses.iter().map(|address| (*address).to_owned()).collect();
    }

    /// A relay the next closing is asked about.
    pub fn watch(&self, device_id: &str, host: &str) {
        lock(&self.0).relays.0.push((device_id.to_owned(), host.to_owned()));
    }

    pub fn closed(&self, device_id: &str, host: &str) -> bool {
        lock(&self.0).relays.1.contains(&(device_id.to_owned(), host.to_owned()))
    }
}

#[async_trait]
impl NetworkSharingListening for FakeListener {
    async fn start(&self, port: u16, _: Arc<NetworkSharingService>, keeps_trying: bool) -> TrailResult<()> {
        let mut state = lock(&self.0);
        if state.taken_ports.contains(&port) {
            if keeps_trying {
                return Ok(());
            }
            return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "In use.")
                .detail("reason", NETWORK_SHARING_PORT_IN_USE_REASON));
        }
        state.running = true;
        Ok(())
    }

    async fn stop(&self) {
        lock(&self.0).running = false;
    }

    fn bound_addresses(&self) -> Vec<String> {
        let state = lock(&self.0);
        if state.running { state.addresses.clone() } else { Vec::new() }
    }

    fn has_local_network(&self) -> bool {
        !lock(&self.0).addresses.is_empty()
    }

    fn close_relays(&self, should_close: &dyn Fn(&str, &str) -> bool) {
        let mut state = lock(&self.0);
        let closed = state.relays.0.iter().filter(|(device, host)| should_close(device, host)).cloned().collect();
        state.relays.1 = closed;
    }
}

pub struct Fixture {
    /// Removed with the fixture that made it.
    _folder: Option<tempfile::TempDir>,
    pub directory: PathBuf,
    pub clock: TestClock,
    pub listener: Arc<FakeListener>,
    pub service: Arc<NetworkSharingService>,
}

fn service(
    directory: PathBuf,
    listener: Arc<FakeListener>,
    clock: TestClock,
    use_grace: Duration,
) -> Arc<NetworkSharingService> {
    let mut configuration = NetworkSharingServiceConfiguration::new(directory, listener);
    configuration.use_grace = use_grace;
    configuration.now = Arc::new(move || *lock(&clock.0));
    configuration.resolve_name = Arc::new(|_| async { Some("Ada's phone".to_owned()) }.boxed());
    configuration.local_host_name = Arc::new(|| Some("ada-mac.local".to_owned()));
    NetworkSharingService::new(configuration)
}

impl Fixture {
    pub fn new(use_grace: Duration) -> Self {
        let folder = tempfile::tempdir().unwrap();
        let directory = folder.path().join("network-sharing");
        let clock = TestClock::default();
        let listener = Arc::new(FakeListener::default());
        let service = service(directory.clone(), listener.clone(), clock.clone(), use_grace);
        Self { _folder: Some(folder), directory, clock, listener, service }
    }

    pub async fn sharing() -> Self {
        let fixture = Self::new(Duration::ZERO);
        fixture.service.add_domain("example.com").unwrap();
        fixture.service.set_enabled(true).await.unwrap();
        fixture
    }

    /// The same folder and clock, as after the daemon starts again.
    pub fn rebooted(&self) -> Self {
        let listener = Arc::new(FakeListener::default());
        let service = service(self.directory.clone(), listener.clone(), self.clock.clone(), Duration::ZERO);
        Self { _folder: None, directory: self.directory.clone(), clock: self.clock.clone(), listener, service }
    }

    pub fn invitation_path(&self) -> String {
        let url = self.service.start_invitation().unwrap().url;
        url[url.find("/add/").expect("an invitation path")..].to_owned()
    }

    /// Opens an invitation as a browser; the device's code.
    pub async fn add_device(&self, source: &str, user_agent: &str, cookie: Option<&str>) -> String {
        let path = self.invitation_path();
        let location = self.location(&path, source, user_agent, cookie).await;
        location.strip_prefix("/setup/").expect("the steps of a device").to_owned()
    }

    pub async fn add_phone(&self, source: &str) -> String {
        self.add_device(source, IPHONE_AGENT, None).await
    }

    pub async fn get(&self, request: Get<'_>) -> String {
        let Get { path, source, browser, user_agent, language, mac, cookie } = request;
        let accept = if browser { "text/html" } else { "*/*" };
        let cookie = cookie.map_or_else(String::new, |code| {
            format!("\r\nCookie: a=b; {}={code}", NetworkSharingRequest::DEVICE_COOKIE)
        });
        let head = format!(
            "GET {path} HTTP/1.1\r\nHost: {mac}:7412\r\nUser-Agent: {user_agent}\r\nAccept: {accept}\r\n\
             Accept-Language: {language}{cookie}"
        );
        let request = NetworkSharingRequest::parse(head.as_bytes()).expect("a usable head");
        match self.service.answer(&request, source, MAC).await {
            NetworkSharingAnswer::Respond(bytes) => String::from_utf8(bytes).unwrap(),
            NetworkSharingAnswer::Relay { .. } => panic!("expected an answer, not a relay"),
        }
    }

    pub async fn text(&self, path: &str, source: &str) -> String {
        self.get(Get::new(path, source)).await
    }

    pub async fn location(&self, path: &str, source: &str, user_agent: &str, cookie: Option<&str>) -> String {
        let answer = self.get(Get { browser: true, user_agent, cookie, ..Get::new(path, source) }).await;
        let line = answer.split("\r\n").find_map(|line| line.strip_prefix("Location: "));
        line.expect("a redirect").to_owned()
    }

    /// The device a tunnel is relayed for; `None` when it is refused.
    pub async fn connect(&self, host: &str, source: &str) -> Option<String> {
        let head = format!("CONNECT {host}:443 HTTP/1.1");
        let request = NetworkSharingRequest::parse(head.as_bytes())?;
        match self.service.answer(&request, source, MAC).await {
            NetworkSharingAnswer::Relay { device_id, port: 443, preface: None, .. } => Some(device_id),
            _ => None,
        }
    }

    pub fn first_device(&self) -> trail_network::NetworkSharingDeviceEntry {
        self.service.snapshot().unwrap().devices.first().cloned().expect("a device")
    }
}

pub struct Get<'a> {
    pub path: &'a str,
    pub source: &'a str,
    pub browser: bool,
    pub user_agent: &'a str,
    pub language: &'a str,
    pub mac: &'a str,
    pub cookie: Option<&'a str>,
}

impl<'a> Get<'a> {
    pub fn new(path: &'a str, source: &'a str) -> Self {
        Self { path, source, browser: false, user_agent: IPHONE_AGENT, language: "en", mac: MAC, cookie: None }
    }
}
