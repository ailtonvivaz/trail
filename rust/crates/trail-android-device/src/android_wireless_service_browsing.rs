//! The daemon's own view of the Wireless debugging phones on the network.

use std::collections::HashSet;
use std::sync::Arc;

use mdns_sd::{ServiceDaemon, ServiceEvent};
use trail_base::{Buffering, EventStream, OwnedTask, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Android, "device.wireless.browse");

/// The `_adb-tls-connect._tcp` instances Wireless debugging phones announce, as the Trail daemon
/// itself sees them. The adb server has its own mDNS; when the two disagree, the adb server is the
/// one that lacks macOS Local Network access (see `AndroidWirelessPairing`).
pub trait AndroidWirelessServiceBrowsing: Send + Sync {
    /// The full set of announced instance names (`adb-<serial>-<suffix>`), yielded when the browse
    /// starts and after every change. The stream ends when the browse fails or is dropped.
    fn announcements(&self) -> EventStream<HashSet<String>>;
}

/// An mDNS browse from the daemon's own process. The daemon inherits the app's Local Network
/// permission, so this sees the phone even when the adb server (another responsible process) does
/// not.
#[derive(Debug, Clone, Copy, Default)]
pub struct MdnsADBServiceBrowser;

impl MdnsADBServiceBrowser {
    pub const SERVICE_TYPE: &'static str = "_adb-tls-connect._tcp";
    const DOMAIN_TYPE: &'static str = "_adb-tls-connect._tcp.local.";
}

fn instance_name(full_name: &str) -> Option<String> {
    full_name.strip_suffix(MdnsADBServiceBrowser::DOMAIN_TYPE)?.strip_suffix('.').map(str::to_owned)
}

impl AndroidWirelessServiceBrowsing for MdnsADBServiceBrowser {
    fn announcements(&self) -> EventStream<HashSet<String>> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let started = ServiceDaemon::new()
            .and_then(|daemon| daemon.browse(Self::DOMAIN_TYPE).map(|events| (daemon, events)));
        let (daemon, events) = match started {
            Ok(started) => started,
            Err(error) => {
                LOG.debug("adb service browse failed", &[("error", LogValue::private(error))]);
                return stream;
            }
        };
        // An empty set first: "browsing, nothing announced".
        sender.send(HashSet::new());
        let announced = sender.clone();
        let task = OwnedTask::spawn(async move {
            let mut names = HashSet::new();
            while let Ok(event) = events.recv_async().await {
                let changed = match event {
                    ServiceEvent::ServiceFound(_, full_name) => {
                        instance_name(&full_name).is_some_and(|name| names.insert(name))
                    }
                    ServiceEvent::ServiceRemoved(_, full_name) => {
                        instance_name(&full_name).is_some_and(|name| names.remove(&name))
                    }
                    _ => false,
                };
                if changed {
                    announced.send(names.clone());
                }
            }
            announced.finish();
        });
        sender.on_termination(move |_| {
            drop(task);
            if let Err(error) = daemon.shutdown() {
                LOG.debug("adb service browse did not stop", &[("error", LogValue::private(error))]);
            }
        });
        stream
    }
}

/// The browser this host has.
pub fn default_adb_service_browser() -> Arc<dyn AndroidWirelessServiceBrowsing> {
    Arc::new(MdnsADBServiceBrowser)
}

/// No browse at all: announcements never arrive, so no Local Network evidence comes from a
/// mismatch. For tests and hosts that must not touch Bonjour.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidNoWirelessServiceBrowser;

impl AndroidWirelessServiceBrowsing for AndroidNoWirelessServiceBrowser {
    fn announcements(&self) -> EventStream<HashSet<String>> {
        event_stream(Buffering::Newest(1)).1
    }
}
