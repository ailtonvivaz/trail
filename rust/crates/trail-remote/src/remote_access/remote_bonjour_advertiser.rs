//! Announces the remote listener on the local network as `_trail._tcp`, so Trail Mobile finds this
//! computer without typing an address. Only while the listener is up: off means invisible.
//!
//! macOS refuses multicast to Trail when it has no Local Network permission (the person denied it,
//! or turned it off later in System Settings). That is `local_network_denied`; the announcement is
//! tried again every `denied_retry_interval` until it registers (the permission was given back) or
//! is withdrawn.
//!
//! The TXT record carries what the app needs to tell computers apart and to check the QR it scans
//! against the computer it found, never a secret:
//! - `id`: the daemon ID;
//! - `fp`: the first 8 bytes of the CA fingerprint (16 hex characters);
//! - `pv`: the daemon's protocol version;
//! - `np`: `1` while this computer accepts a nearby pairing request (an approver is present and
//!   nearby pairing is not paused), else `0`; the app hides "Pair" on `0`. A hint, not a gate: the
//!   daemon decides again when the request arrives.

use std::io::ErrorKind;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::Duration;

use mdns_sd::{IfKind, IfPredicate, ServiceDaemon, ServiceInfo};
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock};
use trail_logging::{LogValue, Logger};

use crate::support::multicast_dns;

/// What the listener announces.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteBonjourAnnouncement {
    /// Addresses with an active listener, in stable order.
    pub addresses: Vec<IpAddr>,
    pub name: String,
    pub port: i64,
    pub daemon_id: String,
    pub fingerprint: String,
    pub protocol_version: String,
    pub nearby_pairing: bool,
}

impl RemoteBonjourAnnouncement {
    /// Interface names vary by platform and can be edited by the user.
    fn announces_on(&self, interface: &if_addrs::Interface) -> bool {
        self.addresses.contains(&interface.ip())
    }

    /// The TXT record's keys and values, in a stable order.
    pub fn txt_entries(&self) -> Vec<(String, String)> {
        vec![
            ("id".to_owned(), self.daemon_id.clone()),
            ("fp".to_owned(), self.fingerprint.chars().take(16).collect()),
            ("pv".to_owned(), self.protocol_version.clone()),
            ("np".to_owned(), if self.nearby_pairing { "1" } else { "0" }.to_owned()),
        ]
    }
}

/// How a registration came out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteBonjourRegistrationOutcome {
    Registered,
    /// macOS refused the announcement for lack of Local Network permission.
    LocalNetworkDenied,
    /// Any other failure, as the responder described it.
    Failed(String),
}

/// The registration outcomes and the denial they leave. `received` runs with the advertiser's
/// state locked; `denied` is read from anywhere.
pub struct RemoteBonjourReplies {
    logger: Logger,
    denied: Mutex<bool>,
    /// Set with each registration; runs on a denial.
    on_denied: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    /// Also hears a recovery during a retry, even if no interface changed.
    permission_changed: OnceLock<Box<dyn Fn() + Send + Sync>>,
}

impl RemoteBonjourReplies {
    pub fn new(logger: Logger) -> Self {
        Self { logger, denied: Mutex::new(false), on_denied: Mutex::new(None), permission_changed: OnceLock::new() }
    }

    pub fn denied(&self) -> bool {
        *self.denied.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn set_on_denied(&self, on_denied: Option<Box<dyn Fn() + Send + Sync>>) {
        *self.on_denied.lock().unwrap_or_else(PoisonError::into_inner) = on_denied;
    }

    pub fn reset(&self) {
        self.set_on_denied(None);
        self.replace_denied(false);
    }

    fn replace_denied(&self, denied: bool) -> bool {
        let previous = std::mem::replace(&mut *self.denied.lock().unwrap_or_else(PoisonError::into_inner), denied);
        if previous != denied
            && let Some(notify) = self.permission_changed.get()
        {
            notify();
        }
        previous
    }

    /// A success clears a denial; a denial is recorded and retried; any other failure is logged.
    pub fn received(&self, outcome: &RemoteBonjourRegistrationOutcome, name: &str) {
        match outcome {
            RemoteBonjourRegistrationOutcome::Registered => {
                if self.replace_denied(false) {
                    self.logger
                        .notice("Remote listener announced on Bonjour again: Local Network permission is back", &[]);
                }
            }
            RemoteBonjourRegistrationOutcome::LocalNetworkDenied => {
                if !self.replace_denied(true) {
                    self.logger.notice("macOS denied Local Network to the remote listener's Bonjour announcement", &[]);
                }
                if let Some(on_denied) = &*self.on_denied.lock().unwrap_or_else(PoisonError::into_inner) {
                    on_denied();
                }
            }
            RemoteBonjourRegistrationOutcome::Failed(error) => self.logger.error(
                "Bonjour reported an error for the remote listener",
                &[("dnssd.error", LogValue::private(error)), ("name", LogValue::private(name))],
            ),
        }
    }
}

#[derive(Default)]
struct AdvertiserState {
    /// The responder of the live registration.
    responder: Option<ServiceDaemon>,
    /// The full name the live registration answers to.
    registered: Option<String>,
    /// The live announcement, registered again after a denial.
    current: Option<RemoteBonjourAnnouncement>,
    /// Bumped by each registration and withdrawal, so a scheduled retry of an older one does
    /// nothing.
    generation: u64,
    retry: Option<OwnedTask<()>>,
}

/// The remote listener's announcement.
pub struct RemoteBonjourAdvertiser {
    registrar: Registrar,
}

impl RemoteBonjourAdvertiser {
    pub const SERVICE_TYPE: &'static str = "_trail._tcp";

    pub fn new(logger: Logger) -> Self {
        Self::with_retry(logger, Duration::from_secs(10), ContinuousRuntimeClock::shared())
    }

    pub fn with_retry(logger: Logger, denied_retry_interval: Duration, clock: SharedClock) -> Self {
        Self {
            registrar: Registrar {
                logger,
                denied_retry_interval,
                clock,
                replies: Arc::new(RemoteBonjourReplies::new(logger)),
                state: Arc::new(Mutex::new(AdvertiserState::default())),
            },
        }
    }

    /// Whether macOS refused the announcement for lack of Local Network permission. `false` while
    /// nothing is announced.
    pub fn local_network_denied(&self) -> bool {
        self.registrar.replies.denied()
    }

    /// The listener's change signal, installed once. Called with the registration locked.
    pub fn on_permission_change(&self, notify: impl Fn() + Send + Sync + 'static) {
        if self.registrar.replies.permission_changed.set(Box::new(notify)).is_err() {
            self.registrar.logger.debug("The remote listener already observes Local Network permission", &[]);
        }
    }

    /// Registers the service, replacing an earlier announcement.
    pub fn advertise(&self, announcement: RemoteBonjourAnnouncement) {
        let mut state = self.registrar.lock();
        self.registrar.deregister_locked(&mut state);
        state.current = Some(announcement.clone());
        self.registrar.register_locked(&mut state, &announcement);
    }

    /// Replaces the TXT record of the live announcement (the name and port stay).
    pub fn update(&self, announcement: RemoteBonjourAnnouncement) {
        let mut state = self.registrar.lock();
        if state.current.is_some() {
            state.current = Some(announcement.clone());
        }
        let Some(responder) = &state.responder else { return };
        let registered = service_info(&announcement).and_then(|info| responder.register(info));
        if let Err(error) = registered {
            self.registrar.logger.error(
                "Bonjour TXT update of the remote listener failed",
                &[("dnssd.error", LogValue::private(error))],
            );
        }
    }

    /// Withdraws the announcement, if any.
    pub fn withdraw(&self) {
        let mut state = self.registrar.lock();
        self.registrar.deregister_locked(&mut state);
    }

    /// The TXT record wire format: each entry is a length byte and `key=value` (RFC 6763 §6).
    pub fn txt_record(entries: &[(String, String)]) -> Vec<u8> {
        let mut bytes = Vec::new();
        for (key, value) in entries {
            let item = format!("{key}={value}");
            let item = &item.as_bytes()[..item.len().min(255)];
            bytes.push(u8::try_from(item.len()).unwrap_or(u8::MAX));
            bytes.extend_from_slice(item);
        }
        bytes
    }
}

impl Drop for RemoteBonjourAdvertiser {
    fn drop(&mut self) {
        let mut state = self.registrar.lock();
        state.generation += 1;
        state.retry = None;
        self.registrar.replies.reset();
        deregister_reference_locked(&mut state, &self.registrar.logger);
    }
}

/// Registers and withdraws the announcement; what a scheduled retry shares with the advertiser.
#[derive(Clone)]
struct Registrar {
    logger: Logger,
    denied_retry_interval: Duration,
    clock: SharedClock,
    replies: Arc<RemoteBonjourReplies>,
    state: Arc<Mutex<AdvertiserState>>,
}

impl Registrar {
    fn lock(&self) -> MutexGuard<'_, AdvertiserState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Registers `announcement`, with no live registration.
    fn register_locked(&self, state: &mut AdvertiserState, announcement: &RemoteBonjourAnnouncement) {
        state.generation += 1;
        let registration = state.generation;
        let Ok(port) = u16::try_from(announcement.port) else {
            self.logger.error(
                "Remote listener port does not fit a Bonjour announcement",
                &[("port", LogValue::public(announcement.port))],
            );
            return;
        };
        if local_network_refused() {
            self.replies.received(&RemoteBonjourRegistrationOutcome::LocalNetworkDenied, &announcement.name);
            state.retry = Some(self.retry_later(registration));
            return;
        }
        let registered = ServiceDaemon::new().and_then(|responder| {
            // Only the interfaces the listener listens on: Wi-Fi and Ethernet, IPv4.
            responder.disable_interface(IfKind::All)?;
            let bound = announcement.clone();
            responder.enable_interface(IfKind::Predicate(IfPredicate::new(move |interface| {
                bound.announces_on(interface)
            })))?;
            let info = service_info(announcement)?;
            let full_name = info.get_fullname().to_owned();
            responder.register(info)?;
            Ok((responder, full_name))
        });
        match registered {
            Ok((responder, full_name)) => {
                state.responder = Some(responder);
                state.registered = Some(full_name);
                self.replies.received(&RemoteBonjourRegistrationOutcome::Registered, &announcement.name);
                let registrar = self.clone();
                // A denial reported later retries without the state locked by whoever reported it.
                self.replies.set_on_denied(Some(Box::new(move || {
                    let registrar = registrar.clone();
                    tokio::spawn(async move {
                        registrar.clock.sleep_for(registrar.denied_retry_interval).await;
                        registrar.retry(registration);
                    });
                })));
                self.logger.info("Remote listener announced on Bonjour", &[("port", LogValue::public(port))]);
            }
            Err(error) => self.logger.error(
                "Bonjour announcement of the remote listener failed",
                &[("dnssd.error", LogValue::private(error))],
            ),
        }
    }

    /// After a denial, registers again later: macOS keeps refusing until the person gives the
    /// permission back, and says nothing when they do.
    fn retry_later(&self, registration: u64) -> OwnedTask<()> {
        let registrar = self.clone();
        OwnedTask::spawn(async move {
            registrar.clock.sleep_for(registrar.denied_retry_interval).await;
            registrar.retry(registration);
        })
    }

    fn retry(&self, registration: u64) {
        let mut state = self.lock();
        if state.generation != registration {
            return;
        }
        let Some(announcement) = state.current.clone() else { return };
        self.logger.debug("Retrying the remote listener's Bonjour announcement after a Local Network denial", &[]);
        deregister_reference_locked(&mut state, &self.logger);
        self.register_locked(&mut state, &announcement);
    }

    /// Withdraws the announcement for good (off, or replaced): no retry, no denial left.
    fn deregister_locked(&self, state: &mut AdvertiserState) {
        state.generation += 1;
        state.current = None;
        state.retry = None;
        self.replies.reset();
        if state.responder.is_none() {
            return;
        }
        deregister_reference_locked(state, &self.logger);
        self.logger.debug("Remote listener Bonjour announcement withdrawn", &[]);
    }
}

/// Ends the live registration and its responder.
fn deregister_reference_locked(state: &mut AdvertiserState, logger: &Logger) {
    let Some(responder) = state.responder.take() else { return };
    if let Some(full_name) = state.registered.take()
        && let Err(error) = responder.unregister(&full_name)
    {
        logger.debug("Bonjour announcement was not unregistered", &[("dnssd.error", LogValue::private(error))]);
    }
    if let Err(error) = responder.shutdown() {
        logger.debug("Bonjour responder did not shut down", &[("dnssd.error", LogValue::private(error))]);
    }
}

/// The service of `announcement`: `<name>._trail._tcp.local.` on a host name of its own, with the
/// addresses of the interfaces it is announced on.
fn service_info(announcement: &RemoteBonjourAnnouncement) -> mdns_sd::Result<ServiceInfo> {
    let entries = announcement.txt_entries();
    let properties: Vec<(&str, &str)> = entries.iter().map(|(key, value)| (key.as_str(), value.as_str())).collect();
    let prefix: String = announcement.daemon_id.chars().filter(char::is_ascii_alphanumeric).take(8).collect();
    let port = u16::try_from(announcement.port).unwrap_or(0);
    ServiceInfo::new(
        &format!("{}.local.", RemoteBonjourAdvertiser::SERVICE_TYPE),
        &announcement.name,
        &format!("trail-{prefix}.local."),
        announcement.addresses.as_slice(),
        port,
        properties.as_slice(),
    )
}

/// Whether the system refuses this process multicast on the local network: a question sent to
/// the multicast DNS group comes back as "no route to host".
fn local_network_refused() -> bool {
    let Ok(socket) = std::net::UdpSocket::bind(SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))) else { return false };
    let Some(query) = multicast_dns::ptr_query(0, &format!("{}.local.", RemoteBonjourAdvertiser::SERVICE_TYPE)) else {
        return false;
    };
    match socket.send_to(&query, SocketAddr::from((Ipv4Addr::new(224, 0, 0, 251), 5353))) {
        Ok(_) => false,
        Err(error) => error.kind() == ErrorKind::HostUnreachable,
    }
}

#[cfg(test)]
mod tests {
    use if_addrs::{IfAddr, IfOperStatus, Ifv4Addr, Interface};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use trail_logging::Area;

    use super::*;

    #[test]
    fn permission_changes_signal_denial_and_recovery_once_each() {
        let advertiser = RemoteBonjourAdvertiser::new(Logger::new(Area::Daemon, "remote-access"));
        let changes = Arc::new(AtomicUsize::new(0));
        let count = changes.clone();
        advertiser.on_permission_change(move || {
            count.fetch_add(1, Ordering::SeqCst);
        });
        let replies = &advertiser.registrar.replies;
        for outcome in
            [RemoteBonjourRegistrationOutcome::LocalNetworkDenied, RemoteBonjourRegistrationOutcome::Registered]
        {
            replies.received(&outcome, "Example");
            replies.received(&outcome, "Example");
            let denied = outcome == RemoteBonjourRegistrationOutcome::LocalNetworkDenied;
            assert_eq!(advertiser.local_network_denied(), denied);
            assert_eq!(changes.load(Ordering::SeqCst), if denied { 1 } else { 2 });
        }
    }

    fn interface(name: &str, ip: Ipv4Addr) -> Interface {
        Interface {
            name: name.to_owned(),
            addr: IfAddr::V4(Ifv4Addr { ip, netmask: Ipv4Addr::new(255, 255, 255, 0), prefixlen: 24, broadcast: None }),
            index: None,
            oper_status: IfOperStatus::Up,
            is_p2p: false,
            #[cfg(windows)]
            adapter_name: String::new(),
        }
    }

    #[test]
    fn bonjour_follows_bound_addresses_regardless_of_adapter_name() {
        let first = Ipv4Addr::new(192, 0, 2, 10);
        let next = Ipv4Addr::new(192, 0, 2, 11);
        let mut announcement = RemoteBonjourAnnouncement {
            addresses: vec![first.into()],
            name: "Example".to_owned(),
            port: 7411,
            daemon_id: "example".to_owned(),
            fingerprint: "0123456789abcdef0123".to_owned(),
            protocol_version: "1.0".to_owned(),
            nearby_pairing: true,
        };
        for name in ["Wi-Fi", "Ethernet", "Office", "wlan0", "enp3s0", "en0"] {
            assert!(announcement.announces_on(&interface(name, first)), "{name}");
            assert!(!announcement.announces_on(&interface(name, next)), "{name}");
        }
        let info = service_info(&announcement).unwrap();
        assert_eq!(info.get_fullname(), "Example._trail._tcp.local.");
        assert!(!info.is_addr_auto());
        assert_eq!(info.get_addresses(), &[IpAddr::V4(first)].into());
        assert_eq!(info.get_property_val_str("fp"), Some("0123456789abcdef"));
        assert_eq!(info.get_property_val_str("np"), Some("1"));

        announcement.addresses = vec![next.into()];
        announcement.nearby_pairing = false;
        assert!(!announcement.announces_on(&interface("Wi-Fi", first)));
        assert!(announcement.announces_on(&interface("Ethernet", next)));
        let updated = service_info(&announcement).unwrap();
        assert_eq!(updated.get_addresses(), &[IpAddr::V4(next)].into());
        assert_eq!(updated.get_property_val_str("np"), Some("0"));
    }
}
