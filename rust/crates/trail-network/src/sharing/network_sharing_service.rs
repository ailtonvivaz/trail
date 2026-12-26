//! Lets physical devices on the same Wi-Fi reach the person's domains through this Mac's network
//! and VPN.
//!
//! Each device keeps, in its Wi-Fi settings, an automatic proxy address of its own (a PAC file this
//! Mac serves). The file sends only the domains here; everything else goes straight out, with or
//! without Trail. Encrypted traffic is relayed as it is: Trail never opens it.
//!
//! The address is a secret: the proxy relays only for the IP that last fetched a file with a known
//! one, and only to the domains. A device gets its address from a page it opens with an invitation,
//! which works once. Devices fetch automatic proxy files over plain HTTP, so whoever can read the
//! Wi-Fi's traffic could take a device's place and reach the domains; what devices and servers say
//! to each other stays encrypted.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_remote::LocalNetworkDeviceName;

use crate::sharing::network_sharing_domains::NetworkSharingDomains;
use crate::sharing::network_sharing_page::{NetworkSharingPage, NetworkSharingSetup};
use crate::sharing::network_sharing_request::{NetworkSharingAnswer, NetworkSharingRequest, NetworkSharingTarget};
use crate::sharing::network_sharing_response::NetworkSharingResponse;
use crate::sharing::network_sharing_store::{
    NetworkSharingDevice, NetworkSharingDeviceKind, NetworkSharingSettings, NetworkSharingStore,
};

static LOG: Logger = Logger::new(Area::Daemon, "network-sharing");

/// The reason detail of a listener that could not take its port.
pub const NETWORK_SHARING_PORT_IN_USE_REASON: &str = "port_in_use";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Accepts devices on the local network and relays what [`NetworkSharingService`] allows.
#[async_trait]
pub trait NetworkSharingListening: Send + Sync {
    /// Listens on every local network address this Mac has, now and as they change. One that does
    /// not open is tried again later. Fails when there is an address and none opened, unless it
    /// `keeps_trying`.
    async fn start(&self, port: u16, service: Arc<NetworkSharingService>, keeps_trying: bool) -> TrailResult<()>;
    async fn stop(&self);
    fn bound_addresses(&self) -> Vec<String>;
    /// This Mac has a local network address, bound or not.
    fn has_local_network(&self) -> bool;
    /// Closes the open relays that `should_close` picks, by device and server name.
    fn close_relays(&self, should_close: &dyn Fn(&str, &str) -> bool);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NetworkSharingIssue {
    NoLocalNetwork,
    PortUnavailable,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkSharingDeviceEntry {
    pub device: NetworkSharingDevice,
    pub in_use: bool,
    pub address_changed: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkSharingSnapshot {
    pub enabled: bool,
    pub port: u16,
    pub addresses: Vec<String>,
    /// Why devices cannot connect while sharing is on.
    pub issue: Option<NetworkSharingIssue>,
    pub domains: Vec<String>,
    pub devices: Vec<NetworkSharingDeviceEntry>,
}

impl NetworkSharingSnapshot {
    pub fn listening(&self) -> bool {
        !self.addresses.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkSharingInvitation {
    pub url: String,
    pub expires_at: SystemTime,
}

pub type NetworkSharingNameResolver = Arc<dyn Fn(String) -> BoxFuture<'static, Option<String>> + Send + Sync>;

/// What a service is built from; `new` gives the production values.
pub struct NetworkSharingServiceConfiguration {
    pub directory: PathBuf,
    pub listener: Arc<dyn NetworkSharingListening>,
    pub port: u16,
    pub use_grace: Duration,
    pub now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    pub resolve_name: NetworkSharingNameResolver,
    /// This Mac's name on the local network (`ada-mac.local`), which stays when its address
    /// changes.
    pub local_host_name: Arc<dyn Fn() -> Option<String> + Send + Sync>,
    pub clock: SharedClock,
}

impl NetworkSharingServiceConfiguration {
    pub fn new(directory: impl Into<PathBuf>, listener: Arc<dyn NetworkSharingListening>) -> Self {
        Self {
            directory: directory.into(),
            listener,
            port: NetworkSharingService::DEFAULT_PORT,
            use_grace: Duration::from_secs(60),
            now: Arc::new(SystemTime::now),
            resolve_name: Arc::new(|address| {
                async move {
                    LocalNetworkDeviceName::resolve(Some(&address), "", LocalNetworkDeviceName::DEFAULT_TIMEOUT).await
                }
                .boxed()
            }),
            local_host_name: Arc::new(trail_host::local_host_name),
            clock: ContinuousRuntimeClock::shared(),
        }
    }
}

struct Invitation {
    expires_at: SystemTime,
    /// The IP address and device of who opened it. The same device may open the page again (a
    /// reload).
    used_by: Option<(String, String)>,
}

#[derive(Default)]
struct State {
    cached: Option<NetworkSharingSettings>,
    invitations: HashMap<String, Invitation>,
    open_relays: HashMap<String, usize>,
    /// Devices whose last relay just closed: in use until this ends, because apps open and close
    /// connections all the time.
    settling: HashMap<String, (u64, OwnedTask<()>)>,
    settling_count: u64,
    /// Devices that fetched their automatic proxy file since they last read a QR code.
    set_up: HashSet<String>,
}

pub struct NetworkSharingService {
    configuration: NetworkSharingServiceConfiguration,
    store: NetworkSharingStore,
    state: Mutex<State>,
    signal: ChangeSignal<()>,
    /// Serializes turning on and off: each awaits the listener.
    transition: tokio::sync::Mutex<()>,
    me: Weak<NetworkSharingService>,
}

impl NetworkSharingService {
    pub const DEFAULT_PORT: u16 = 7412;
    /// Ports tried from the configured one when another process (a second Trail on this Mac) holds
    /// it.
    pub const PORT_ATTEMPTS: u16 = 20;
    pub const INVITATION_LIFETIME: Duration = Duration::from_secs(90);
    /// An IP is taken for the same device this long after it last used the proxy. Wi-Fi leases
    /// move on.
    pub const IP_ADDRESS_LIFETIME: Duration = Duration::from_secs(7 * 24 * 60 * 60);
    /// A device that reads a QR code without the cookie of a previous one is known by its IP this
    /// long after it was last seen there. Later, the IP may be another device's.
    pub const RECOGNITION_LIFETIME: Duration = Duration::from_secs(24 * 60 * 60);
    /// A device whose Wi-Fi settings never used its address leaves the list after this long.
    pub const UNUSED_DEVICE_LIFETIME: Duration = Duration::from_secs(24 * 60 * 60);

    pub fn new(configuration: NetworkSharingServiceConfiguration) -> Arc<Self> {
        let store = NetworkSharingStore::new(configuration.directory.clone());
        Arc::new_cyclic(|me| Self {
            configuration,
            store,
            state: Mutex::default(),
            signal: ChangeSignal::new(),
            transition: tokio::sync::Mutex::new(()),
            me: me.clone(),
        })
    }

    /// Signals after each change.
    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    /// The listener's addresses changed (Wi-Fi joined or left).
    pub fn addresses_changed(&self) {
        self.signal.notify_all();
    }

    fn now(&self) -> SystemTime {
        (self.configuration.now)()
    }

    fn listener(&self) -> &Arc<dyn NetworkSharingListening> {
        &self.configuration.listener
    }

    /// Listens again at boot when sharing was left on.
    pub async fn restore(self: &Arc<Self>) {
        let restored = match self.settings() {
            // On the same port, once it is free: the devices' Wi-Fi settings have it.
            Ok(settings) if settings.enabled => self.listener().start(settings.port, self.clone(), true).await,
            Ok(_) => Ok(()),
            Err(error) => Err(error),
        };
        if let Err(error) = restored {
            LOG.error("Network sharing could not be restored at boot", &[("error.type", LogValue::error_type(&error))]);
        }
        self.signal.notify_all();
    }

    pub async fn stop_listening(&self) {
        self.listener().stop().await;
    }

    pub fn snapshot(&self) -> TrailResult<NetworkSharingSnapshot> {
        let settings = self.settings()?;
        let addresses = if settings.enabled { self.listener().bound_addresses() } else { Vec::new() };
        let issue = if !settings.enabled || !addresses.is_empty() {
            None
        } else if self.listener().has_local_network() {
            Some(NetworkSharingIssue::PortUnavailable)
        } else {
            Some(NetworkSharingIssue::NoLocalNetwork)
        };
        let name = (self.configuration.local_host_name)();
        let state = lock(&self.state);
        let devices = settings
            .devices
            .iter()
            .filter(|device| !self.is_abandoned(device))
            .map(|device| NetworkSharingDeviceEntry {
                in_use: settings.enabled
                    && (state.open_relays.contains_key(&device.id) || state.settling.contains_key(&device.id)),
                // Nothing to compare with while there is no local network.
                address_changed: !addresses.is_empty()
                    && (!(addresses.contains(&device.host) || name.as_ref() == Some(&device.host))
                        || device.port != settings.port),
                device: device.clone(),
            })
            .collect();
        drop(state);
        Ok(NetworkSharingSnapshot {
            enabled: settings.enabled,
            port: settings.port,
            addresses,
            issue,
            domains: settings.domains,
            devices,
        })
    }

    // MARK: - The person's changes

    /// Runs to its end even when the request that asked for it goes away.
    pub async fn set_enabled(self: &Arc<Self>, enabled: bool) -> TrailResult<NetworkSharingSnapshot> {
        let service = self.clone();
        let applied = tokio::spawn(async move {
            let _serialized = service.transition.lock().await;
            let applied = service.apply(enabled).await;
            service.signal.notify_all();
            applied
        });
        match applied.await {
            Ok(applied) => applied?,
            Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
            Err(_) => {
                return Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is draining or stopped."));
            }
        }
        self.snapshot()
    }

    pub fn add_domain(&self, text: &str) -> TrailResult<NetworkSharingSnapshot> {
        let domain = NetworkSharingDomains::normalized(text).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A domain is a host name such as hml.example.com, or a pattern with * such as *.example.com.",
            )
            .detail("reason", "invalid_domain")
            .detail("domain", text)
        })?;
        self.update(|settings| {
            if !settings.domains.contains(&domain) {
                settings.domains.push(domain.clone());
            }
        })?;
        self.snapshot()
    }

    pub async fn remove_domain(self: &Arc<Self>, text: &str) -> TrailResult<NetworkSharingSnapshot> {
        let domain = NetworkSharingDomains::normalized(text).unwrap_or_else(|| text.to_owned());
        if !self.settings()?.domains.contains(&domain) {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "That domain is not in the list.")
                .detail("reason", "not_listed")
                .detail("domain", text));
        }
        self.update(|settings| settings.domains.retain(|listed| *listed != domain))?;
        let settings = self.settings()?;
        self.listener().close_relays(&|_, host| !NetworkSharingDomains::cover(host, &settings.domains));
        if settings.domains.is_empty() && settings.enabled {
            return self.set_enabled(false).await;
        }
        self.snapshot()
    }

    pub fn remove_device(&self, id: &str) -> TrailResult<NetworkSharingSnapshot> {
        if !self.settings()?.devices.iter().any(|device| device.id == id) {
            return Err(TrailError::new(TrailErrorCode::TargetNotFound, "No device in network sharing has that ID.")
                .detail("reason", "not_listed")
                .detail("deviceId", id));
        }
        self.update(|settings| settings.devices.retain(|device| device.id != id))?;
        {
            let mut state = lock(&self.state);
            state.invitations.retain(|_, invitation| invitation.used_by.as_ref().is_none_or(|used| used.1 != id));
            state.set_up.remove(id);
            state.settling.remove(id);
        }
        self.listener().close_relays(&|device_id, _| device_id == id);
        self.snapshot()
    }

    /// The link one device opens to be added. Earlier ones keep working until they expire: a device
    /// may have read the previous QR code just before it was replaced.
    pub fn start_invitation(&self) -> TrailResult<NetworkSharingInvitation> {
        let settings = self.settings()?;
        if !settings.enabled {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Turn network sharing on before adding a device.",
            )
            .detail("reason", "network_sharing_off"));
        }
        let Some(address) = self.listener().bound_addresses().into_iter().next() else {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "This Mac is not on a local network.")
                .retryable(true)
                .detail("reason", "no_local_network"));
        };
        let now = self.now();
        let token = secret(SECRET_LENGTH)?;
        let expires_at = now + Self::INVITATION_LIFETIME;
        let mut state = lock(&self.state);
        state.invitations.retain(|_, invitation| invitation.expires_at > now);
        state.invitations.insert(token.clone(), Invitation { expires_at, used_by: None });
        Ok(NetworkSharingInvitation { url: format!("http://{address}:{}/add/{token}", settings.port), expires_at })
    }

    /// Ends those not used yet. A device may still reload the page it opened with its own.
    pub fn end_invitations(&self) {
        lock(&self.state).invitations.retain(|_, invitation| invitation.used_by.is_some());
    }

    // MARK: - What the listener asks

    /// What to do with a request from `source` that arrived at this Mac's address `host`.
    pub async fn answer(&self, request: &NetworkSharingRequest, source: &str, host: &str) -> NetworkSharingAnswer {
        let answer = match self.decide(request, source, host).await {
            Ok(answer) => answer,
            Err(error) => {
                LOG.error("A network sharing request failed", &[("error.type", LogValue::error_type(&error))]);
                NetworkSharingAnswer::Respond(NetworkSharingResponse::unavailable())
            }
        };
        // Why a device's Wi-Fi settings do not work shows only here. Never the path: it holds the
        // secret.
        if let (NetworkSharingTarget::Local { path }, NetworkSharingAnswer::Respond(bytes)) = (&request.target, &answer)
        {
            let route = if path.starts_with("/add/") {
                "invitation"
            } else if path.starts_with("/setup/") {
                "page"
            } else {
                "address"
            };
            let status: i64 =
                bytes.get(9..12).and_then(|code| std::str::from_utf8(code).ok()?.parse().ok()).unwrap_or(0);
            LOG.debug(
                "Network sharing answered a device",
                &[
                    ("route", LogValue::public(route)),
                    ("status", LogValue::public(status)),
                    ("browser", LogValue::public(request.is_browser())),
                    ("agent", LogValue::private(request.user_agent.chars().take(24).collect::<String>())),
                    ("source", LogValue::private(source)),
                ],
            );
        }
        answer
    }

    async fn decide(
        &self,
        request: &NetworkSharingRequest,
        source: &str,
        host: &str,
    ) -> TrailResult<NetworkSharingAnswer> {
        use NetworkSharingAnswer::Respond;

        let settings = self.settings()?;
        if !settings.enabled {
            return Ok(Respond(NetworkSharingResponse::refused()));
        }
        Ok(match &request.target {
            NetworkSharingTarget::Tunnel { host, port } => self.relay(source, host, *port, None, &settings),
            NetworkSharingTarget::Forward { host, port, head } => {
                self.relay(source, host, *port, Some(head.clone()), &settings)
            }
            NetworkSharingTarget::Check { code } => {
                let set_up = settings.devices.iter().any(|device| {
                    device.code == *code
                        && device.ip_address.as_deref() == Some(source)
                        && device.last_used_at.is_some()
                });
                Respond(if set_up { NetworkSharingResponse::checked() } else { NetworkSharingResponse::refused() })
            }
            NetworkSharingTarget::Local { path } => {
                if request.method != "GET" && request.method != "HEAD" {
                    return Ok(Respond(NetworkSharingResponse::not_found()));
                }
                let response = self.local(path, request, source, host, settings.port).await?;
                Respond(if request.method == "HEAD" { NetworkSharingResponse::head_only(&response) } else { response })
            }
        })
    }

    /// False when the device or the domain was removed while the relay was opening: it must close.
    pub fn relay_opened(&self, device_id: &str, host: &str) -> bool {
        let first = {
            let mut state = lock(&self.state);
            let count = state.open_relays.entry(device_id.to_owned()).or_default();
            *count += 1;
            *count == 1
        };
        self.touch(device_id);
        let settled = lock(&self.state).settling.remove(device_id);
        if settled.is_none() && first {
            self.signal.notify_all();
        }
        lock(&self.state).cached.as_ref().is_some_and(|settings| {
            settings.enabled
                && settings.devices.iter().any(|device| device.id == device_id)
                && NetworkSharingDomains::cover(host, &settings.domains)
        })
    }

    pub fn relay_closed(&self, device_id: &str) {
        let none_left = {
            let mut state = lock(&self.state);
            let left = state.open_relays.get(device_id).copied().unwrap_or(0).saturating_sub(1);
            if left == 0 {
                state.open_relays.remove(device_id);
            } else {
                state.open_relays.insert(device_id.to_owned(), left);
            }
            left == 0
        };
        self.touch(device_id);
        if none_left {
            self.settle(device_id);
        }
    }

    /// In use for a while longer, with no relay open.
    fn settle(&self, device_id: &str) {
        let mut state = lock(&self.state);
        let listed =
            state.cached.as_ref().is_some_and(|settings| settings.devices.iter().any(|device| device.id == device_id));
        if !listed {
            return;
        }
        state.settling_count += 1;
        let generation = state.settling_count;
        let (service, id) = (self.me.clone(), device_id.to_owned());
        let (clock, grace) = (self.configuration.clock.clone(), self.configuration.use_grace);
        let task = OwnedTask::spawn(async move {
            clock.sleep_for(grace).await;
            let Some(service) = service.upgrade() else { return };
            {
                let mut state = lock(&service.state);
                // Another relay opened, or the device was removed.
                if state.settling.get(&id).is_none_or(|(current, _)| *current != generation) {
                    return;
                }
                state.settling.remove(&id);
            }
            service.signal.notify_all();
        });
        state.settling.insert(device_id.to_owned(), (generation, task));
    }

    // MARK: - Private

    fn relay(
        &self,
        source: &str,
        host: &str,
        port: u16,
        preface: Option<Vec<u8>>,
        settings: &NetworkSharingSettings,
    ) -> NetworkSharingAnswer {
        let oldest = self.now() - Self::IP_ADDRESS_LIFETIME;
        let device = settings.devices.iter().find(|device| {
            device.ip_address.as_deref() == Some(source) && device.last_used_at.is_some_and(|used| used > oldest)
        });
        match device {
            Some(device) if NetworkSharingDomains::cover(host, &settings.domains) => {
                NetworkSharingAnswer::Relay { device_id: device.id.clone(), host: host.to_owned(), port, preface }
            }
            _ => {
                LOG.debug("Network sharing refused a connection", &[("source", LogValue::private(source))]);
                NetworkSharingAnswer::Respond(NetworkSharingResponse::refused())
            }
        }
    }

    async fn local(
        &self,
        path: &str,
        request: &NetworkSharingRequest,
        source: &str,
        host: &str,
        port: u16,
    ) -> TrailResult<Vec<u8>> {
        let expired = || NetworkSharingResponse::page(&NetworkSharingPage::expired(&request.accept_language), &[]);
        let parts: Vec<&str> = path.split('/').filter(|part| !part.is_empty()).collect();
        let device_with = |code: &str| -> TrailResult<Option<NetworkSharingDevice>> {
            Ok(self.settings()?.devices.into_iter().find(|device| device.code == code))
        };
        Ok(match parts.as_slice() {
            ["add", token] => match self.redeem(token, request, source, host).await? {
                Some(device) => NetworkSharingResponse::added(&device.code),
                None => expired(),
            },
            ["setup", code] => {
                let Some(device) = device_with(code)? else { return Ok(expired()) };
                // By name, an iPhone or iPad takes seconds more to open every page while Trail is
                // closed.
                let named = (device.kind == NetworkSharingDeviceKind::Android)
                    .then(|| (self.configuration.local_host_name)())
                    .flatten()
                    .map(|name| format!("http://{name}:{port}"));
                let check = format!("http://{}", NetworkSharingRequest::CHECK_HOST);
                let address = format!("http://{host}:{port}/{}", device.code);
                let named_address = named.as_ref().map(|named| format!("{named}/{}", device.code));
                let check_url = format!("{check}/{}", device.code);
                let page = NetworkSharingPage::setup(&NetworkSharingSetup {
                    address: &address,
                    named_address: named_address.as_deref(),
                    check_url: &check_url,
                    kind: device.kind,
                    was_used: device.last_used_at.is_some(),
                    accept_language: &request.accept_language,
                });
                let connects: Vec<String> = named.into_iter().chain([check]).collect();
                NetworkSharingResponse::page(&page, &connects)
            }
            ["setup", code, "status"] => match device_with(code)? {
                Some(device) => {
                    let ready = lock(&self.state).set_up.contains(&device.id);
                    NetworkSharingResponse::json(&format!(r#"{{"ready":{ready}}}"#))
                }
                None => NetworkSharingResponse::not_found(),
            },
            [code] => {
                let Some(device) = device_with(code)? else { return Ok(NetworkSharingResponse::not_found()) };
                // Pasted into the browser instead of the Wi-Fi settings: back to the steps.
                if request.is_browser() {
                    return Ok(NetworkSharingResponse::redirect(&format!("/setup/{}", device.code)));
                }
                // The device reaches the proxy the way it reached this file.
                let by_name = (self.configuration.local_host_name)().as_deref() == Some(request.host.as_str());
                let mac_host = if by_name { request.host.as_str() } else { host };
                self.bind(&device.id, source, mac_host, port)?;
                lock(&self.state).set_up.insert(device.id.clone());
                if let Some(model) = request.android_model() {
                    self.rename(&device.id, &model)?;
                }
                NetworkSharingResponse::proxy_file(&self.settings()?.domains, mac_host, port)
            }
            _ => NetworkSharingResponse::not_found(),
        })
    }

    /// The device an invitation is for: the one already in the list when it reads a code again,
    /// with the same address, else a new one.
    async fn redeem(
        &self,
        token: &str,
        request: &NetworkSharingRequest,
        source: &str,
        host: &str,
    ) -> TrailResult<Option<NetworkSharingDevice>> {
        let now = self.now();
        let used_by = match lock(&self.state).invitations.get(token) {
            Some(invitation) if invitation.expires_at > now => invitation.used_by.clone(),
            _ => return Ok(None),
        };
        if let Some((ip_address, device_id)) = used_by {
            if ip_address != source {
                return Ok(None);
            }
            return Ok(self.settings()?.devices.into_iter().find(|device| device.id == device_id));
        }
        let kind = NetworkSharingDeviceKind::from_user_agent(&request.user_agent);
        let port = self.settings()?.port;
        let mut device = match self.known(request.device_code.as_deref(), kind, source)? {
            Some(device) => device,
            None => NetworkSharingDevice {
                id: format!("share-{}", secret(8)?),
                code: secret(SECRET_LENGTH)?,
                name: None,
                kind,
                added_at: now,
                host: host.to_owned(),
                port,
                ip_address: Some(source.to_owned()),
                last_used_at: None,
            },
        };
        device.added_at = now;
        if device.last_used_at.is_none() {
            // Not in its Wi-Fi settings yet: the address it is about to copy is the current one.
            device.host = host.to_owned();
            device.port = port;
            device.ip_address = Some(source.to_owned());
        }
        // Claimed before the name is asked: another device must not use the invitation meanwhile.
        {
            let mut state = lock(&self.state);
            match state.invitations.get_mut(token) {
                Some(invitation) if invitation.used_by.is_none() => {
                    invitation.used_by = Some((source.to_owned(), device.id.clone()));
                }
                _ => return Ok(None),
            }
            state.set_up.remove(&device.id);
        }
        self.update(|settings| {
            settings.devices.retain(|other| other.id == device.id || !self.is_abandoned(other));
            match settings.devices.iter_mut().find(|other| other.id == device.id) {
                Some(listed) => *listed = device.clone(),
                None => settings.devices.push(device.clone()),
            }
        })?;
        LOG.info("A device was added to network sharing", &[("device", LogValue::id(&device.id))]);
        // Android announces a random name, new each time. Its model comes with its automatic proxy
        // file.
        if kind != NetworkSharingDeviceKind::Android
            && let Some(name) = (self.configuration.resolve_name)(source.to_owned()).await
        {
            self.rename(&device.id, &name)?;
        }
        Ok(Some(device))
    }

    fn rename(&self, device_id: &str, name: &str) -> TrailResult<()> {
        self.update(|settings| {
            if let Some(device) = settings.devices.iter_mut().find(|device| device.id == device_id) {
                device.name = Some(name.to_owned());
            }
        })
    }

    /// By the cookie its browser kept. Without one (another browser, a private tab, a new address
    /// of this Mac), by its IP while that is recent.
    fn known(
        &self,
        code: Option<&str>,
        kind: NetworkSharingDeviceKind,
        source: &str,
    ) -> TrailResult<Option<NetworkSharingDevice>> {
        let devices = self.settings()?.devices;
        if let Some(code) = code
            && let Some(device) = devices.iter().find(|device| device.code == code)
        {
            return Ok(Some(device.clone()));
        }
        let oldest = self.now() - Self::RECOGNITION_LIFETIME;
        Ok(devices.into_iter().rev().find(|device| {
            device.ip_address.as_deref() == Some(source)
                && device.kind == kind
                && device.last_used_at.map_or(device.added_at, |used| used.max(device.added_at)) > oldest
        }))
    }

    /// The device's Wi-Fi settings fetched its file from `source`: the proxy takes it from there
    /// now. The IP leaves whoever had it before.
    fn bind(&self, device_id: &str, source: &str, host: &str, port: u16) -> TrailResult<()> {
        let now = self.now();
        let Some(device) = self.settings()?.devices.into_iter().find(|device| device.id == device_id) else {
            return Ok(());
        };
        let current = device.ip_address.as_deref() == Some(source)
            && device.last_used_at.is_some()
            && device.host == host
            && device.port == port;
        if current {
            self.touch(device_id);
            return Ok(());
        }
        self.update(|settings| {
            for device in &mut settings.devices {
                if device.id == device_id {
                    device.ip_address = Some(source.to_owned());
                    device.host = host.to_owned();
                    device.port = port;
                    device.last_used_at = Some(now);
                } else if device.ip_address.as_deref() == Some(source) {
                    device.ip_address = None;
                }
            }
        })
    }

    /// The last use is kept in memory and written at most once a minute: every page opens
    /// connections.
    fn touch(&self, device_id: &str) {
        let now = self.now();
        let mut state = lock(&self.state);
        let Some(settings) = state.cached.as_mut() else { return };
        let Some(device) = settings.devices.iter_mut().find(|device| device.id == device_id) else { return };
        let recent = device
            .last_used_at
            .is_some_and(|used| now.duration_since(used).map_or(true, |elapsed| elapsed <= Duration::from_secs(60)));
        if recent {
            return;
        }
        device.last_used_at = Some(now);
        if let Err(error) = self.store.save(settings) {
            LOG.debug("A device's last use could not be saved", &[("error.type", LogValue::error_type(&error))]);
        }
    }

    fn is_abandoned(&self, device: &NetworkSharingDevice) -> bool {
        device.last_used_at.is_none()
            && self.now().duration_since(device.added_at).is_ok_and(|age| age > Self::UNUSED_DEVICE_LIFETIME)
    }

    async fn apply(self: &Arc<Self>, enabled: bool) -> TrailResult<()> {
        let settings = self.settings()?;
        if !enabled {
            self.update(|settings| settings.enabled = false)?;
            self.end_invitations();
            self.listener().stop().await;
            return Ok(());
        }
        if settings.domains.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Add a domain before turning network sharing on.",
            )
            .detail("reason", "no_domains"));
        }
        let started = match self.start_listener().await {
            Ok(()) => self.update(|settings| settings.enabled = true),
            Err(error) => Err(error),
        };
        if started.is_err() {
            // Off in the settings means no open port.
            self.listener().stop().await;
        }
        started
    }

    async fn start_listener(self: &Arc<Self>) -> TrailResult<()> {
        let wanted = self.settings()?.port;
        for port in wanted..=wanted.saturating_add(Self::PORT_ATTEMPTS - 1) {
            match self.listener().start(port, self.clone(), false).await {
                Ok(()) => {
                    // The port that opened is kept: it is in the devices' Wi-Fi settings.
                    if port != wanted {
                        self.update(|settings| settings.port = port)?;
                    }
                    return Ok(());
                }
                Err(error) if error.detail_value("reason") == Some(NETWORK_SHARING_PORT_IN_USE_REASON) => {
                    LOG.notice(
                        "Network sharing port is in use; trying the next one",
                        &[("port", LogValue::public(port))],
                    );
                }
                Err(error) => return Err(error),
            }
        }
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            format!("Network sharing could not open a port from {wanted}."),
        )
        .retryable(true)
        .detail("reason", NETWORK_SHARING_PORT_IN_USE_REASON))
    }

    fn settings(&self) -> TrailResult<NetworkSharingSettings> {
        self.load(&mut lock(&self.state))
    }

    fn load(&self, state: &mut State) -> TrailResult<NetworkSharingSettings> {
        if let Some(cached) = &state.cached {
            return Ok(cached.clone());
        }
        let port = self.configuration.port;
        let mut loaded = self.store.load()?.unwrap_or_else(|| NetworkSharingSettings::new(port));
        if loaded.port == 0 {
            loaded.port = port;
        }
        state.cached = Some(loaded.clone());
        Ok(loaded)
    }

    fn update(&self, change: impl FnOnce(&mut NetworkSharingSettings)) -> TrailResult<()> {
        {
            let mut state = lock(&self.state);
            let current = self.load(&mut state)?;
            let mut updated = current.clone();
            change(&mut updated);
            if updated == current {
                return Ok(());
            }
            self.store.save(&updated)?;
            state.cached = Some(updated);
        }
        self.signal.notify_all();
        Ok(())
    }
}

const SECRET_LENGTH: usize = 26;

/// Letters and digits that are not mistaken for one another. [`SECRET_LENGTH`] of them hold 128
/// bits: the address is copied, never typed.
fn secret(length: usize) -> TrailResult<String> {
    const ALPHABET: &[u8] = b"abcdefghjkmnpqrstuvwxyz23456789";
    // The largest multiple of the alphabet's size in a byte, so no letter is likelier.
    let limit = 256 - 256 % ALPHABET.len();
    let mut secret = String::with_capacity(length);
    let mut bytes = [0_u8; 32];
    while secret.len() < length {
        getrandom::fill(&mut bytes).map_err(|error| {
            TrailError::new(TrailErrorCode::Internal, format!("No random bytes for network sharing: {error}"))
        })?;
        let needed = length - secret.len();
        secret.extend(
            bytes
                .iter()
                .map(|byte| usize::from(*byte))
                .filter(|byte| *byte < limit)
                .take(needed)
                .map(|byte| char::from(ALPHABET[byte % ALPHABET.len()])),
        );
    }
    Ok(secret)
}
