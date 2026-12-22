//! Where the remote listener listens: this Mac's addresses on the local network
//! (`TrailRemoteLocalNetwork`), and nothing else. It never binds every interface (`0.0.0.0`): a VPN
//! tunnel or a personal hotspot's carrier side would otherwise reach the listener too.

use std::collections::BTreeMap;
use std::pin::Pin;

use futures_util::stream::{self, Stream, StreamExt};
use trail_logging::{Area, LogValue, Logger};

use crate::trail_remote_pairing::trail_remote_local_network::{InterfaceAddress, Subnet, TrailRemoteLocalNetwork};

static LOG: Logger = Logger::new(Area::Daemon, "remote-access");

/// One address the remote listener listens on, and who may connect to it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct RemoteListenAddress {
    pub address: String,
    /// Sources the listener accepts on this address; `None` for a private address (any source).
    /// An address from a public range only takes peers of its own subnet.
    pub allowed_sources: Option<Subnet>,
}

impl RemoteListenAddress {
    pub fn new(address: impl Into<String>, allowed_sources: Option<Subnet>) -> Self {
        Self { address: address.into(), allowed_sources }
    }

    pub fn admits(&self, source: &str) -> bool {
        self.allowed_sources.is_none_or(|subnet| subnet.contains(source))
    }
}

/// What the Mac's network looks like now, so a notification where nothing changed is dropped.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteListenPathSignature {
    /// Every address of every interface, as `address/prefix`, sorted.
    pub interfaces: Vec<String>,
    pub local_addresses: Vec<RemoteListenAddress>,
}

/// Yields once each time the Mac's network changes.
pub type RemoteNetworkChanges = Pin<Box<dyn Stream<Item = ()> + Send>>;

/// The listener's addresses and the network's changes.
#[derive(Debug, Clone, Copy)]
pub struct RemoteListenAddresses;

impl RemoteListenAddresses {
    /// IPv4 addresses of the Mac's up Wi-Fi and Ethernet interfaces (`en*`, `bridge*`). A private
    /// address (RFC 1918) takes any source. An address from a public range (some offices and
    /// coworkings number their Wi-Fi that way) takes only peers on its own subnet, and only when
    /// that subnet is narrow (`TrailRemoteLocalNetwork::MINIMUM_PUBLIC_RANGE_PREFIX`). VPN tunnels
    /// (`utun`) and link-local addresses (`169.254.x.x`) are left out.
    pub fn current() -> Vec<RemoteListenAddress> {
        Self::resolve(&TrailRemoteLocalNetwork::interface_addresses())
    }

    pub fn resolve(interfaces: &[InterfaceAddress]) -> Vec<RemoteListenAddress> {
        let mut by_address: BTreeMap<String, RemoteListenAddress> = BTreeMap::new();
        for entry in interfaces {
            if !entry.is_local_network() || by_address.contains_key(&entry.address) {
                continue;
            }
            let allowed_sources = if entry.is_private() { None } else { Some(entry.subnet) };
            by_address.insert(entry.address.clone(), RemoteListenAddress::new(entry.address.clone(), allowed_sources));
        }
        by_address.into_values().collect()
    }

    pub fn is_private(address: &str) -> bool {
        TrailRemoteLocalNetwork::is_private(address)
    }

    /// True only when a later snapshot of the network differs from the previous one. The first
    /// snapshot is absorbed without a change.
    pub fn should_emit_change(
        previous: Option<&RemoteListenPathSignature>,
        current: &RemoteListenPathSignature,
    ) -> bool {
        previous.is_some_and(|previous| previous != current)
    }

    /// Yields whenever the Mac's network changes (Wi-Fi joined or left, cable plugged, an address
    /// added or removed), so listeners follow the active addresses. Ends at once when the host's
    /// address changes cannot be watched.
    pub fn network_changes() -> RemoteNetworkChanges {
        let watcher = match if_watch::tokio::IfWatcher::new() {
            Ok(watcher) => watcher,
            Err(error) => {
                LOG.debug("Network changes cannot be watched", &[("error", LogValue::error(&error))]);
                return Box::pin(stream::empty());
            }
        };
        let signatures = watcher.filter_map(|event| async move {
            if let Err(error) = event {
                LOG.debug("Network change could not be read", &[("error", LogValue::error(&error))]);
            }
            Some(Self::signature())
        });
        // The network as it is when watching starts is absorbed: only what changes after it counts.
        let changes = signatures
            .scan(Some(Self::signature()), |previous: &mut Option<RemoteListenPathSignature>, current| {
                let emit = Self::should_emit_change(previous.as_ref(), &current);
                *previous = Some(current);
                std::future::ready(Some(emit))
            })
            .filter_map(|emit| std::future::ready(emit.then_some(())));
        Box::pin(changes)
    }

    /// The network as it is now.
    fn signature() -> RemoteListenPathSignature {
        let mut interfaces: Vec<String> = match trail_host::interface_ipv4_addresses() {
            Ok(entries) => entries
                .into_iter()
                .map(|entry| format!("{}:{}/{}", entry.interface, entry.address, entry.netmask))
                .collect(),
            Err(error) => {
                LOG.debug("Interface addresses could not be read", &[("error", LogValue::error(&error))]);
                Vec::new()
            }
        };
        interfaces.sort();
        interfaces.dedup();
        RemoteListenPathSignature { interfaces, local_addresses: Self::current() }
    }
}
