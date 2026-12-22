use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::CStr;
use std::net::{IpAddr, ToSocketAddrs};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};

use crate::locked;
use crate::native::dnssd::{Found, POLICY_DENIED, SERVICE_NOT_RUNNING, ServiceBrowser, ServiceKey, Wait, resolve_host};

static LOG: Logger = Logger::new(Area::Ios, "device-network-browser");

const SERVICE_TYPE: &str = "_apple-mobdev2._tcp";
const SERVICE_TYPE_C: &CStr = c"_apple-mobdev2._tcp";
/// How long a denial has to arrive before the browser reports itself ready.
const READY_GRACE: Duration = Duration::from_millis(500);
const RESOLVE_TIMEOUT: Duration = Duration::from_secs(5);

/// One `_apple-mobdev2._tcp` advertisement: the service and the TXT values the pair-record match
/// needs.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosBonjourAdvertisement {
    pub name: String,
    pub service_type: String,
    pub domain: String,
    pub identifier: String,
    /// Every TXT value whose key starts with `authTag` (a phone may carry more than one).
    pub auth_tags: Vec<String>,
}

impl IosBonjourAdvertisement {
    pub fn new(name: impl Into<String>, identifier: impl Into<String>, auth_tags: Vec<String>) -> Self {
        Self {
            name: name.into(),
            service_type: SERVICE_TYPE.to_owned(),
            domain: "local.".to_owned(),
            identifier: identifier.into(),
            auth_tags,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosBonjourBrowserState {
    Ready,
    /// The Local Network permission is denied (or not granted yet): the browser sees nothing.
    LocalNetworkDenied,
    /// A transient problem: the system keeps the browser and resumes it.
    Failed(String),
    /// The browser stopped for good: its stream ends; the owner starts a new one.
    Terminated(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosBonjourBrowserEvent {
    Added(IosBonjourAdvertisement),
    Changed(IosBonjourAdvertisement),
    Removed { name: String },
    State(IosBonjourBrowserState),
}

pub trait IosBonjourBrowsing: Send + Sync {
    /// Starts browsing; the stream ends after `stop()`.
    fn start(&self) -> EventStream<IosBonjourBrowserEvent>;
    fn stop(&self);
}

#[async_trait]
pub trait IosServiceResolving: Send + Sync {
    /// The IPv4 address of the advertised service, `None` when it does not resolve in time.
    async fn resolve_ipv4(&self, advertisement: &IosBonjourAdvertisement) -> Option<String>;
}

/// The writing end of a browse thread's stop pipe: dropping it stops the thread.
type StopHandle = Arc<Mutex<Option<UnixStream>>>;

/// A browse of `_apple-mobdev2._tcp` with the TXT record, through mDNSResponder. The daemon inherits
/// the Local Network permission of the app that launched it.
#[derive(Default)]
pub struct IosNwBonjourBrowser {
    current: Mutex<Option<StopHandle>>,
}

impl IosNwBonjourBrowser {
    pub fn new() -> Self {
        Self::default()
    }
}

impl IosBonjourBrowsing for IosNwBonjourBrowser {
    fn start(&self) -> EventStream<IosBonjourBrowserEvent> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let (stop_reader, stop_writer) = match UnixStream::pair() {
            Ok(pair) => pair,
            Err(error) => {
                terminate(&sender, error.to_string());
                return stream;
            }
        };
        let handle: StopHandle = Arc::new(Mutex::new(Some(stop_writer)));
        let consumer_gone = handle.clone();
        sender.on_termination(move |_| drop(locked(&consumer_gone).take()));
        let events = sender.clone();
        let thread = std::thread::Builder::new()
            .name("trail-ios-network-browser".to_owned())
            .spawn(move || browse(&events, &stop_reader));
        if let Err(error) = thread {
            terminate(&sender, error.to_string());
        }
        *locked(&self.current) = Some(handle);
        stream
    }

    fn stop(&self) {
        if let Some(handle) = locked(&self.current).take() {
            drop(locked(&handle).take());
        }
    }
}

impl Drop for IosNwBonjourBrowser {
    fn drop(&mut self) {
        self.stop();
    }
}

fn state(sender: &EventSender<IosBonjourBrowserEvent>, state: IosBonjourBrowserState) {
    LOG.debug("network browser state", &[("state", LogValue::private(format!("{state:?}")))]);
    sender.send(IosBonjourBrowserEvent::State(state));
}

fn terminate(sender: &EventSender<IosBonjourBrowserEvent>, message: String) {
    state(sender, IosBonjourBrowserState::Terminated(message));
    sender.finish();
}

#[derive(Default)]
struct Instance {
    interfaces: HashSet<u32>,
    advertisement: Option<IosBonjourAdvertisement>,
}

fn browse(sender: &EventSender<IosBonjourBrowserEvent>, stop: &UnixStream) {
    let mut browser = match ServiceBrowser::start(SERVICE_TYPE_C) {
        Ok(browser) => browser,
        Err(POLICY_DENIED) => {
            state(sender, IosBonjourBrowserState::LocalNetworkDenied);
            // Stays, as the system's browser does, until the owner stops it.
            let mut byte = [0];
            if let Err(error) = std::io::Read::read(&mut &*stop, &mut byte) {
                LOG.debug("network browser stop wait failed", &[("error", LogValue::error(&error))]);
            }
            return;
        }
        Err(error) => return terminate(sender, format!("DNS service error {error}")),
    };
    let mut instances: HashMap<ServiceKey, Instance> = HashMap::new();
    let mut ready = false;
    loop {
        let mut found = Vec::new();
        match browser.wait(stop.as_raw_fd(), (!ready).then_some(READY_GRACE)) {
            Wait::Ready => match browser.process() {
                Ok(batch) => found = batch,
                Err(error) => return terminate(sender, format!("DNS service error {error}")),
            },
            Wait::TimedOut => {}
            Wait::Stopped => return,
            Wait::Failed => return terminate(sender, "The DNS service connection failed.".to_owned()),
        }
        if !ready {
            ready = true;
            if !found.iter().any(|found| matches!(found, Found::Error(POLICY_DENIED))) {
                state(sender, IosBonjourBrowserState::Ready);
            }
        }
        for found in found {
            match found {
                Found::Service { key, interface, added: true } => {
                    instances.entry(key.clone()).or_default().interfaces.insert(interface);
                    if let Err(error) = browser.query_txt(&key) {
                        LOG.debug("service TXT record not queried", &[("error", LogValue::public(i64::from(error)))]);
                    }
                }
                Found::Service { key, interface, added: false } => {
                    let Some(instance) = instances.get_mut(&key) else { continue };
                    instance.interfaces.remove(&interface);
                    if instance.interfaces.is_empty() {
                        instances.remove(&key);
                        browser.forget(&key);
                        sender.send(IosBonjourBrowserEvent::Removed { name: key.name });
                    }
                }
                Found::Txt { key, record } => {
                    let Some(instance) = instances.get_mut(&key) else { continue };
                    let Some(advertisement) = advertisement(&key, &record) else { continue };
                    if instance.advertisement.as_ref() == Some(&advertisement) {
                        continue;
                    }
                    let event = match instance.advertisement.replace(advertisement.clone()) {
                        None => IosBonjourBrowserEvent::Added(advertisement),
                        Some(_) => IosBonjourBrowserEvent::Changed(advertisement),
                    };
                    sender.send(event);
                }
                Found::Error(POLICY_DENIED) => state(sender, IosBonjourBrowserState::LocalNetworkDenied),
                Found::Error(SERVICE_NOT_RUNNING) => {
                    return terminate(sender, "The DNS service daemon stopped.".to_owned());
                }
                Found::Error(error) => {
                    state(sender, IosBonjourBrowserState::Failed(format!("DNS service error {error}")));
                }
            }
        }
    }
}

/// The entries of a TXT record: each one is a length byte and `key=value`. The first of a repeated
/// key wins; an entry that is not UTF-8 or has no value is skipped.
pub(crate) fn txt_entries(mut record: &[u8]) -> BTreeMap<String, String> {
    let mut entries = BTreeMap::new();
    while let Some((&length, rest)) = record.split_first() {
        let Some((entry, rest)) = rest.split_at_checked(usize::from(length)) else { break };
        if let Some((key, value)) = std::str::from_utf8(entry).ok().and_then(|entry| entry.split_once('=')) {
            entries.entry(key.to_owned()).or_insert_with(|| value.to_owned());
        }
        record = rest;
    }
    entries
}

fn advertisement(key: &ServiceKey, record: &[u8]) -> Option<IosBonjourAdvertisement> {
    let mut entries = txt_entries(record);
    let identifier = entries.remove("identifier")?;
    let auth_tags = entries.into_iter().filter(|(key, _)| key.starts_with("authTag")).map(|(_, value)| value).collect();
    Some(IosBonjourAdvertisement {
        name: key.name.clone(),
        service_type: key.regtype.trim_end_matches('.').to_owned(),
        domain: key.domain.clone(),
        identifier,
        auth_tags,
    })
}

/// Bonjour service -> host name (`DNSServiceResolve`) -> first IPv4 address. IPv6-only phones are out
/// of scope for now.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosDnsServiceResolver;

#[async_trait]
impl IosServiceResolving for IosDnsServiceResolver {
    async fn resolve_ipv4(&self, advertisement: &IosBonjourAdvertisement) -> Option<String> {
        let key = ServiceKey {
            name: advertisement.name.clone(),
            regtype: advertisement.service_type.clone(),
            domain: advertisement.domain.clone(),
        };
        let work = tokio::task::spawn_blocking(move || resolve_blocking(&key));
        work.await.unwrap_or_else(|error| {
            LOG.debug("service resolution ended early", &[("error", LogValue::error(&error))]);
            None
        })
    }
}

/// Blocking, bounded to 5 s plus the address lookup.
fn resolve_blocking(key: &ServiceKey) -> Option<String> {
    let host = match resolve_host(key, RESOLVE_TIMEOUT) {
        Ok(host) => host?,
        Err(error) => {
            LOG.debug("service not resolved", &[("error", LogValue::public(i64::from(error)))]);
            return None;
        }
    };
    match (host.as_str(), 0_u16).to_socket_addrs() {
        Ok(mut addresses) => addresses.find_map(|address| match address.ip() {
            IpAddr::V4(address) => Some(address.to_string()),
            IpAddr::V6(_) => None,
        }),
        Err(error) => {
            LOG.debug("service host has no address", &[("error", LogValue::error(&error))]);
            None
        }
    }
}
