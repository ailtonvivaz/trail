use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use mdns_sd::{Receiver, ResolvedService, ServiceDaemon, ServiceEvent, instance_name_unescaped};
use tokio::sync::watch;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};

use crate::bonjour_browsing::{
    IosBonjourAdvertisement, IosBonjourBrowserEvent, IosBonjourBrowserState, IosBonjourBrowsing, IosServiceResolving,
};
use crate::local_network_path_watch::{IosLocalNetworkPathVerdict, IosLocalNetworkPathWatching};
use crate::locked;

static LOG: Logger = Logger::new(Area::Ios, "device-network-browser");

const SERVICE: &str = "_apple-mobdev2._tcp.local.";
const RESOLVE_TIMEOUT: Duration = Duration::from_secs(5);

/// The mDNS thread of one browse, until somebody ends it.
type RunningBrowse = Arc<Mutex<Option<ServiceDaemon>>>;

type Addresses = watch::Sender<HashMap<String, Ipv4Addr>>;

/// A browse of `_apple-mobdev2._tcp` from this process. The answer that announces a phone also
/// carries its addresses, so the browser resolves them too.
#[derive(Default)]
pub struct IosMdnsBrowser {
    current: Mutex<Option<RunningBrowse>>,
    addresses: Addresses,
}

impl IosBonjourBrowsing for IosMdnsBrowser {
    fn start(&self) -> EventStream<IosBonjourBrowserEvent> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let started = ServiceDaemon::new().and_then(|daemon| daemon.browse(SERVICE).map(|events| (daemon, events)));
        let (daemon, events) = match started {
            Ok(started) => started,
            Err(error) => {
                terminate(&sender, error.to_string());
                return stream;
            }
        };
        let running: RunningBrowse = Arc::new(Mutex::new(Some(daemon)));
        let consumer_gone = running.clone();
        sender.on_termination(move |_| end(&consumer_gone));
        *locked(&self.current) = Some(running.clone());
        sender.send(IosBonjourBrowserEvent::State(IosBonjourBrowserState::Ready));
        tokio::spawn(follow(events, sender, self.addresses.clone(), running));
        stream
    }

    fn stop(&self) {
        if let Some(running) = locked(&self.current).take() {
            end(&running);
        }
    }
}

impl Drop for IosMdnsBrowser {
    fn drop(&mut self) {
        self.stop();
    }
}

#[async_trait]
impl IosServiceResolving for IosMdnsBrowser {
    async fn resolve_ipv4(&self, advertisement: &IosBonjourAdvertisement) -> Option<String> {
        let mut addresses = self.addresses.subscribe();
        let known = addresses.wait_for(|addresses| addresses.contains_key(&advertisement.name));
        match tokio::time::timeout(RESOLVE_TIMEOUT, known).await {
            Ok(addresses) => addresses.ok()?.get(&advertisement.name).map(Ipv4Addr::to_string),
            Err(_) => {
                LOG.debug("service has no IPv4 address", &[("service", LogValue::private(&advertisement.name))]);
                None
            }
        }
    }
}

/// Ends the mDNS thread, which ends its events; a second end finds nothing to do.
fn end(running: &RunningBrowse) {
    if let Some(daemon) = locked(running).take()
        && let Err(error) = daemon.shutdown()
    {
        LOG.debug("network browser did not stop", &[("error", LogValue::private(error))]);
    }
}

fn terminate(sender: &EventSender<IosBonjourBrowserEvent>, message: String) {
    LOG.debug("network browser ended", &[("error", LogValue::private(&message))]);
    sender.send(IosBonjourBrowserEvent::State(IosBonjourBrowserState::Terminated(message)));
    sender.finish();
}

async fn follow(
    events: Receiver<ServiceEvent>,
    sender: EventSender<IosBonjourBrowserEvent>,
    addresses: Addresses,
    running: RunningBrowse,
) {
    let mut advertised = HashMap::new();
    while let Ok(event) = events.recv_async().await {
        if let Some(event) = translate(event, &mut advertised, &addresses) {
            sender.send(event);
        }
    }
    // Whoever ends the browse takes the thread first: with it still here, it ended by itself.
    if locked(&running).is_some() {
        return terminate(&sender, "The mDNS browse ended.".to_owned());
    }
    sender.finish();
}

/// What `event` changes in the phones `advertised`; keeps their addresses.
pub(crate) fn translate(
    event: ServiceEvent,
    advertised: &mut HashMap<String, IosBonjourAdvertisement>,
    addresses: &Addresses,
) -> Option<IosBonjourBrowserEvent> {
    match event {
        ServiceEvent::ServiceResolved(service) => {
            let name = instance_name_unescaped(&service.fullname);
            if let Some(address) = address(&service) {
                addresses.send_if_modified(|known| known.insert(name.clone(), address) != Some(address));
            }
            let entries = service.txt_properties.iter();
            let entries = entries.map(|entry| (entry.key().to_owned(), entry.val_str().to_owned()));
            let advertisement = IosBonjourAdvertisement::from_txt(&name, entries)?;
            match advertised.insert(name, advertisement.clone()) {
                None => Some(IosBonjourBrowserEvent::Added(advertisement)),
                Some(previous) if previous != advertisement => Some(IosBonjourBrowserEvent::Changed(advertisement)),
                Some(_) => None,
            }
        }
        ServiceEvent::ServiceRemoved(_, full_name) => {
            let name = instance_name_unescaped(&full_name);
            addresses.send_if_modified(|known| known.remove(&name).is_some());
            advertised.remove(&name).map(|_| IosBonjourBrowserEvent::Removed { name })
        }
        _ => None,
    }
}

/// The IPv4 address to reach the phone at. IPv6-only phones are out of scope for now.
fn address(service: &ResolvedService) -> Option<Ipv4Addr> {
    service.get_addresses_v4().into_iter().min_by_key(|address| (address.is_link_local(), *address))
}

/// No permission guards the local network here: it is always usable.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosOpenLocalNetworkPath;

impl IosLocalNetworkPathWatching for IosOpenLocalNetworkPath {
    fn watch(&self) -> EventStream<IosLocalNetworkPathVerdict> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        sender.send(IosLocalNetworkPathVerdict::Allowed);
        sender.finish();
        stream
    }
}
