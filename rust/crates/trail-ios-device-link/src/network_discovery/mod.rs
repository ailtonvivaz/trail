//! Finds paired iPhones on the network without usbmuxd and keeps each one's heartbeat.
//!
//! A Bonjour `_apple-mobdev2._tcp` advertisement is matched to a candidate phone by its `authTag`
//! (the pair record's `HostID`, read from usbmuxd on demand); a match registers the phone's IP with
//! the library and opens its heartbeat. The heartbeat is the presence: alive reports the phone on the
//! network with its IP, lost reports it gone and the discovery tries again while the phone is still
//! advertised (bounded backoff; a phone asleep answers `SleepyTime`). A connection that dies young
//! counts as a failure: only one that lasted `stable_connection` starts the backoff over. Bonjour
//! never says a phone left in time, so an advertisement that disappears does not end an alive phone.
//!
//! All state is behind one lock that is never held across an await: after each await the code checks
//! again that what it was working on still stands. Events arrive on streams (order kept); closing a
//! heartbeat blocks up to 5 s, so it runs on a blocking thread.

mod connection;
mod local_network;

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use futures_util::future::{BoxFuture, FutureExt};
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock};
use trail_ios_device_contracts::IosDeviceUdid;
use trail_logging::{Area, LogValue, Logger};

use crate::bonjour_browsing::{
    IosBonjourAdvertisement, IosBonjourBrowserEvent, IosBonjourBrowserState, IosBonjourBrowsing, IosServiceResolving,
};
use crate::direct_network_transport::IosDirectNetworkTransport;
use crate::local_network_path_watch::IosLocalNetworkPathWatching;
use crate::locked;
use crate::network_heartbeat_lease::{IosNetworkHeartbeatLease, UnsharedIosNetworkHeartbeatLease};
use crate::pairing_auth_tag::IosPairingAuthTag;
use crate::usbmuxd_client::{IosPairRecord, IosPairRecordReading};
use connection::{ConnectionHistory, Device, Phase, SHORT_CONNECTIONS_BEFORE_WAITING};

static LOG: Logger = Logger::new(Area::Ios, "device-network-discovery");

/// Whether the Local Network permission lets the browser see the network.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLocalNetworkAccess {
    /// The browser did not report yet.
    Unknown,
    Available,
    Denied,
}

/// A list of UDIDs read on demand.
pub type IosUdidList = Arc<dyn Fn() -> BoxFuture<'static, Vec<String>> + Send + Sync>;
/// A phone present on the network with its IP, or gone (`None`).
pub type IosNetworkPresenceHandler = Arc<dyn Fn(&str, Option<String>) + Send + Sync>;
pub type IosNetworkChangeHandler = Arc<dyn Fn() + Send + Sync>;
pub type IosRetryDelay = Arc<dyn Fn(u32) -> Duration + Send + Sync>;

/// What the discovery works with. The handlers run while the discovery is updating itself: they must
/// not block.
pub struct IosNetworkDiscoveryDependencies {
    pub transport: Arc<dyn IosDirectNetworkTransport>,
    pub pair_records: Arc<dyn IosPairRecordReading>,
    pub known_udids: IosUdidList,
    /// More UDIDs paired with this computer (on a Mac from CoreDevice, which costs a process run):
    /// asked only when an advertisement matched no candidate, never at start.
    pub paired_udids: IosUdidList,
    pub browser: Arc<dyn IosBonjourBrowsing>,
    pub resolver: Arc<dyn IosServiceResolving>,
    pub heartbeat_lease: Arc<dyn IosNetworkHeartbeatLease>,
    pub retry_delay: IosRetryDelay,
    pub browser_restart_delay: IosRetryDelay,
    pub path_watcher: Arc<dyn IosLocalNetworkPathWatching>,
    /// How long a heartbeat has to live to count as a good one.
    pub stable_connection: Duration,
    /// Times the life of a heartbeat and the retries.
    pub clock: SharedClock,
}

impl IosNetworkDiscoveryDependencies {
    /// The system's browser, resolver and path watch, no other Trail and no known phone.
    pub fn new(transport: Arc<dyn IosDirectNetworkTransport>, pair_records: Arc<dyn IosPairRecordReading>) -> Self {
        #[cfg(target_os = "macos")]
        let (browser, resolver, path_watcher) = (
            Arc::new(crate::IosNwBonjourBrowser::new()),
            Arc::new(crate::IosDnsServiceResolver),
            Arc::new(crate::IosNwLocalNetworkPathWatch),
        );
        #[cfg(not(target_os = "macos"))]
        let (browser, resolver, path_watcher) = {
            let browser = Arc::new(crate::IosMdnsBrowser::default());
            (browser.clone(), browser, Arc::new(crate::IosOpenLocalNetworkPath))
        };
        Self::with_network(transport, pair_records, browser, resolver, path_watcher)
    }

    /// No other Trail and no known phone.
    pub fn with_network(
        transport: Arc<dyn IosDirectNetworkTransport>,
        pair_records: Arc<dyn IosPairRecordReading>,
        browser: Arc<dyn IosBonjourBrowsing>,
        resolver: Arc<dyn IosServiceResolving>,
        path_watcher: Arc<dyn IosLocalNetworkPathWatching>,
    ) -> Self {
        let none: IosUdidList = Arc::new(|| async { Vec::new() }.boxed());
        Self {
            transport,
            pair_records,
            known_udids: none.clone(),
            paired_udids: none,
            browser,
            resolver,
            heartbeat_lease: Arc::new(UnsharedIosNetworkHeartbeatLease),
            retry_delay: Arc::new(IosNetworkDiscovery::default_retry_delay),
            browser_restart_delay: Arc::new(IosNetworkDiscovery::default_browser_restart_delay),
            path_watcher,
            stable_connection: IosNetworkDiscovery::DEFAULT_STABLE_CONNECTION,
            clock: Arc::new(ContinuousRuntimeClock),
        }
    }
}

#[derive(Default)]
struct State {
    running: bool,
    on_change: Option<IosNetworkPresenceHandler>,
    on_deferred_change: Option<IosNetworkChangeHandler>,
    on_access_change: Option<IosNetworkChangeHandler>,
    /// The one path watch (the denial is per process), with its number: open while a heartbeat failed
    /// as unreachable and the permission has not been shown granted again.
    path_watch: Option<(u64, OwnedTask<()>)>,
    path_watches: u64,
    /// The path watch said denied and has not said allowed since; the browser's ready must not hide
    /// it.
    path_denied: bool,
    /// The browser reported the Local Network denied; it is restarted when the path watch sees the
    /// grant.
    browser_denied: bool,
    /// The number of the browse whose events are wanted.
    browsing: Option<u64>,
    browses: u64,
    lease_watch: Option<OwnedTask<()>>,
    /// Restarts of a browser that failed for good, for the backoff (reset when one becomes ready).
    browser_restarts: u32,
    candidates: BTreeSet<String>,
    records: BTreeMap<String, IosPairRecord>,
    advertisements: BTreeMap<String, IosBonjourAdvertisement>,
    /// Identifiers per advertisement name that already triggered one record refresh for matching
    /// nothing.
    refreshed: HashMap<String, HashSet<String>>,
    devices: BTreeMap<String, Device>,
    next_token: u64,
}

impl State {
    fn matching(&self, advertisement: &IosBonjourAdvertisement) -> Option<String> {
        self.records
            .iter()
            .find(|(_, record)| {
                IosPairingAuthTag::matches(&record.host_id, &advertisement.identifier, &advertisement.auth_tags)
            })
            .map(|(udid, _)| udid.clone())
    }

    /// The service to reach `udid` on: the one it was last seen on, else another one that matches (it
    /// may have come back under another name). `None` when it is no longer advertised.
    fn service_of(&self, udid: &str, preferred: &str) -> Option<String> {
        if self.advertisements.contains_key(preferred) {
            return Some(preferred.to_owned());
        }
        self.advertisements
            .values()
            .find(|advertisement| self.matching(advertisement).as_deref() == Some(udid))
            .map(|advertisement| advertisement.name.clone())
    }
}

struct Inner {
    dependencies: IosNetworkDiscoveryDependencies,
    state: Mutex<State>,
    access: Mutex<IosLocalNetworkAccess>,
    losses: Mutex<HashMap<String, String>>,
    deferred: Mutex<HashSet<String>>,
}

impl Drop for Inner {
    fn drop(&mut self) {
        self.dependencies.browser.stop();
    }
}

/// The direct discovery of iPhones on the network. Clones share it.
#[derive(Clone)]
pub struct IosNetworkDiscovery {
    inner: Arc<Inner>,
}

impl IosNetworkDiscovery {
    pub fn new(dependencies: IosNetworkDiscoveryDependencies) -> Self {
        Self {
            inner: Arc::new(Inner {
                dependencies,
                state: Mutex::default(),
                access: Mutex::new(IosLocalNetworkAccess::Unknown),
                losses: Mutex::default(),
                deferred: Mutex::default(),
            }),
        }
    }

    /// How long a heartbeat has to live to count as a good one.
    pub const DEFAULT_STABLE_CONNECTION: Duration = Duration::from_secs(30);

    /// 5 s, 10 s, 20 s, 40 s, then 60 s while the phone stays advertised.
    pub fn default_retry_delay(failures: u32) -> Duration {
        Duration::from_secs(60.min(5 << failures.saturating_sub(1).min(4)))
    }

    /// 2, 4, 8 … 60 s between restarts of a browser that failed for good.
    pub fn default_browser_restart_delay(restarts: u32) -> Duration {
        Duration::from_secs(60.min(1 << restarts.min(6)))
    }

    /// The Local Network state the browser last reported.
    pub fn local_network_access(&self) -> IosLocalNetworkAccess {
        *locked(&self.inner.access)
    }

    /// Why the heartbeat of `udid` last ended (`timeout`, `sleepy`, `connection`, `refused`,
    /// `unreachable`, or `unresolved` / `endpoint` / `open` when it never started); `None` while it
    /// never failed or after it came back.
    pub fn last_loss_reason(&self, udid: &str) -> Option<String> {
        locked(&self.inner.losses).get(udid).cloned()
    }

    /// Resolve an already matched phone for a requesting client. This never changes presence,
    /// takes a lease or registers a transport. The advertisement can disappear during DNS.
    pub(crate) async fn advertised_address(&self, udid: &str) -> Option<String> {
        let current = || {
            let state = self.inner.state();
            let device = state.devices.get(udid)?;
            let advertisement = state.advertisements.get(&device.advertisement)?;
            (state.running && state.matching(advertisement).as_deref() == Some(udid)).then(|| advertisement.clone())
        };
        let advertisement = current()?;
        let address = self.inner.dependencies.resolver.resolve_ipv4(&advertisement).await?;
        (current().as_ref() == Some(&advertisement)).then_some(address)
    }

    /// Bonjour candidates waiting for the heartbeat lease or its first live answer after handoff.
    pub fn deferred_udids(&self) -> HashSet<String> {
        locked(&self.inner.deferred).clone()
    }

    pub(crate) fn handoff_pending(&self, udid: &str) -> bool {
        // A concurrent surrender must finish publishing the loss of the old route first.
        let state = self.inner.state();
        state.running && locked(&self.inner.deferred).contains(udid)
    }

    /// Only a still-deferred advertisement can take the lease. Once acquired, discovery owns
    /// the connection attempt even if the Session waiting for it is cancelled.
    pub(crate) fn probe_handoff(&self, udid: &str) {
        if let Some(job) = self.inner.begin_reconnect(udid, Phase::Deferred) {
            let inner = self.inner.clone();
            tokio::spawn(async move { inner.finish_connect(Some(job)).await });
        }
    }

    /// Starts browsing. `on_change(udid, ip)` reports a phone present on the network with its IP,
    /// `None` when gone. `on_deferred_change` fires whenever the set of Bonjour-seen phones held by
    /// another Trail changes. `on_access_change` fires whenever `local_network_access` changes.
    ///
    /// Browsing asks for the Local Network permission: only the user's gesture leads here.
    pub async fn start(
        &self,
        on_change: IosNetworkPresenceHandler,
        on_deferred_change: Option<IosNetworkChangeHandler>,
        on_access_change: Option<IosNetworkChangeHandler>,
    ) {
        let inner = &self.inner;
        let mut state = inner.state();
        if state.running {
            return;
        }
        state.running = true;
        state.on_change = Some(on_change);
        state.on_deferred_change = on_deferred_change;
        state.on_access_change = on_access_change;
        inner.start_browsing(&mut state);
        let mut lease_changes = inner.dependencies.heartbeat_lease.changes();
        let weak = Arc::downgrade(inner);
        state.lease_watch = Some(OwnedTask::spawn(async move {
            while lease_changes.next().await.is_some() {
                let Some(inner) = weak.upgrade() else { break };
                inner.reevaluate_deferred().await;
            }
        }));
        let weak = Arc::downgrade(inner);
        inner.dependencies.heartbeat_lease.watch_release_requests(Arc::new(move |udid, requested| {
            if let Some(inner) = weak.upgrade() {
                inner.surrender(udid, requested);
            }
        }));
        drop(state);
        let known = (inner.dependencies.known_udids)();
        let weak = Arc::downgrade(inner);
        tokio::spawn(async move {
            let udids = known.await;
            if let Some(inner) = weak.upgrade() {
                inner.add_candidates(udids).await;
            }
        });
    }

    pub async fn stop(&self) {
        let inner = &self.inner;
        let mut state = inner.state();
        if !state.running {
            return;
        }
        state.running = false;
        state.on_change = None;
        state.on_deferred_change = None;
        state.on_access_change = None;
        state.path_watch = None;
        state.path_denied = false;
        state.browser_denied = false;
        inner.dependencies.browser.stop();
        state.browsing = None;
        state.lease_watch = None;
        for (udid, mut device) in std::mem::take(&mut state.devices) {
            device.tear_down();
            inner.dependencies.transport.clear_endpoint(&udid);
        }
        state.advertisements.clear();
        state.refreshed.clear();
        state.candidates.clear();
        state.records.clear();
        locked(&inner.deferred).clear();
        *locked(&inner.access) = IosLocalNetworkAccess::Unknown;
    }

    /// Phones that may be on the network: the ones usbmuxd lists (any transport) and the ones Trail
    /// remembers.
    pub async fn add_candidates(&self, udids: Vec<String>) {
        self.inner.add_candidates(udids).await;
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        locked(&self.state)
    }

    fn start_browsing(self: &Arc<Self>, state: &mut State) {
        let mut events = self.dependencies.browser.start();
        state.browses += 1;
        let browse = state.browses;
        state.browsing = Some(browse);
        let weak = Arc::downgrade(self);
        tokio::spawn(async move {
            while let Some(event) = events.next().await {
                let Some(inner) = weak.upgrade() else { break };
                if inner.state().browsing != Some(browse) {
                    break;
                }
                inner.handle(event).await;
            }
        });
    }

    /// A browser that failed for good is replaced after a bounded backoff; what was found stays.
    fn restart_browsing(self: &Arc<Self>, state: &mut State, message: &str) {
        state.browser_restarts += 1;
        let delay = (self.dependencies.browser_restart_delay)(state.browser_restarts);
        LOG.notice(
            "network browser failed; restarting",
            &[("error", LogValue::private(message)), ("restarts", LogValue::public(i64::from(state.browser_restarts)))],
        );
        self.dependencies.browser.stop();
        state.browsing = None;
        let weak = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(delay).await;
            let Some(inner) = weak.upgrade() else { return };
            let mut state = inner.state();
            if state.running && state.browsing.is_none() {
                inner.start_browsing(&mut state);
            }
        });
    }

    // Browser

    async fn handle(self: &Arc<Self>, event: IosBonjourBrowserEvent) {
        match event {
            IosBonjourBrowserEvent::Added(advertisement) | IosBonjourBrowserEvent::Changed(advertisement) => {
                {
                    let mut state = self.state();
                    if !state.running {
                        return;
                    }
                    state.advertisements.insert(advertisement.name.clone(), advertisement.clone());
                }
                self.evaluate(advertisement, true).await;
            }
            IosBonjourBrowserEvent::Removed { name } => self.removed(&name),
            IosBonjourBrowserEvent::State(browser_state) => {
                let mut state = self.state();
                if !state.running {
                    return;
                }
                match browser_state {
                    IosBonjourBrowserState::Ready => {
                        state.browser_restarts = 0;
                        // A browser that is ready does not prove the permission came back: the path
                        // watch is the one that says so, and it still says denied.
                        if !state.path_denied {
                            self.set_access(&state, IosLocalNetworkAccess::Available);
                        }
                    }
                    IosBonjourBrowserState::LocalNetworkDenied => {
                        if self.set_access(&state, IosLocalNetworkAccess::Denied) {
                            LOG.notice("Local Network access denied: iPhones on Wi-Fi cannot be found", &[]);
                        }
                        // A browser denied stays waiting after the grant: the watch says when to
                        // start it again.
                        state.browser_denied = true;
                        self.start_path_watch(&mut state);
                    }
                    IosBonjourBrowserState::Failed(message) => {
                        LOG.debug("network browser waiting", &[("error", LogValue::private(message))]);
                    }
                    IosBonjourBrowserState::Terminated(message) => self.restart_browsing(&mut state, &message),
                }
            }
        }
    }

    fn removed(&self, name: &str) {
        let mut state = self.state();
        if !state.running {
            return;
        }
        state.advertisements.remove(name);
        state.refreshed.remove(name);
        let gone: Vec<String> = state
            .devices
            .iter()
            .filter(|(udid, device)| {
                matches!(device.phase, Phase::Waiting | Phase::Deferred)
                    && device.advertisement == name
                    // A phone that comes and goes takes its advertisement with it: dropping it here
                    // would forget how often it did. Its scheduled retry drops it when it is still
                    // gone by then.
                    && (device.retry.is_none() || device.short_connections == 0)
                    && !state
                        .advertisements
                        .values()
                        .any(|advertisement| state.matching(advertisement).as_ref() == Some(*udid))
            })
            .map(|(udid, _)| udid.clone())
            .collect();
        for udid in gone {
            state.devices.remove(&udid);
            self.set_deferred(&state, &udid, false);
        }
    }

    // Pair records

    async fn add_candidates(self: &Arc<Self>, udids: Vec<String>) {
        let new: Vec<String> = {
            let mut state = self.state();
            if !state.running {
                return;
            }
            let new: Vec<String> = udids
                .into_iter()
                .filter(|udid| IosDeviceUdid::is_well_formed(udid) && !state.candidates.contains(udid))
                .collect();
            state.candidates.extend(new.iter().cloned());
            new
        };
        let mut changed = false;
        for udid in &new {
            changed |= self.refresh_record(udid).await;
        }
        if changed {
            self.reevaluate_all().await;
        }
    }

    /// Reads (or re-reads) the record of `udid`; true when it changed.
    async fn refresh_record(&self, udid: &str) -> bool {
        match self.dependencies.pair_records.read_pair_record(udid).await {
            Ok(record) => {
                let mut state = self.state();
                if !state.running {
                    return false;
                }
                let Some(record) = record else {
                    LOG.debug("no pair record for the candidate", &[("device", LogValue::id(udid))]);
                    return state.records.remove(udid).is_some();
                };
                let changed = state.records.get(udid) != Some(&record);
                state.records.insert(udid.to_owned(), record);
                changed
            }
            Err(error) => {
                LOG.debug(
                    "pair record read failed",
                    &[("device", LogValue::id(udid)), ("error", LogValue::error(&error))],
                );
                false
            }
        }
    }

    async fn refresh_all_records(&self) -> bool {
        let mut udids = (self.dependencies.known_udids)().await;
        udids.extend((self.dependencies.paired_udids)().await);
        let candidates: Vec<String> = {
            let mut state = self.state();
            state.candidates.extend(udids.into_iter().filter(|udid| IosDeviceUdid::is_well_formed(udid)));
            state.candidates.iter().cloned().collect()
        };
        let mut changed = false;
        for udid in &candidates {
            changed |= self.refresh_record(udid).await;
        }
        changed
    }

    async fn reevaluate_all(self: &Arc<Self>) {
        let advertisements: Vec<_> = self.state().advertisements.values().cloned().collect();
        for advertisement in advertisements {
            if !self.state().running {
                return;
            }
            self.evaluate(advertisement, false).await;
        }
    }

    // Matching

    async fn evaluate(self: &Arc<Self>, advertisement: IosBonjourAdvertisement, may_refresh: bool) {
        let (mut udid, refresh) = {
            let mut state = self.state();
            let udid = state.matching(&advertisement);
            // Matches nothing: a re-pair changed the HostID, or the phone is new. Read the records
            // again once per advertisement identifier (it rotates), then try again.
            let refresh = udid.is_none()
                && may_refresh
                && state
                    .refreshed
                    .entry(advertisement.name.clone())
                    .or_default()
                    .insert(advertisement.identifier.clone());
            (udid, refresh)
        };
        if refresh {
            self.refresh_all_records().await;
            let state = self.state();
            if !state.running || state.advertisements.get(&advertisement.name) != Some(&advertisement) {
                return;
            }
            udid = state.matching(&advertisement);
        }
        let Some(udid) = udid else {
            LOG.debug("advertisement matches no candidate", &[("service", LogValue::private(&advertisement.name))]);
            return;
        };
        let job = {
            let mut state = self.state();
            let history = match state.devices.get_mut(&udid) {
                Some(device) if !matches!(device.phase, Phase::Waiting | Phase::Deferred) => return,
                // A phone that comes and goes advertises itself every time: its retry is already
                // scheduled and picks up the new advertisement.
                Some(device)
                    if device.retry.is_some() && device.short_connections >= SHORT_CONNECTIONS_BEFORE_WAITING =>
                {
                    device.advertisement.clone_from(&advertisement.name);
                    return;
                }
                Some(device) => device.history(),
                None => ConnectionHistory::default(),
            };
            self.begin_connect(&mut state, &udid, &advertisement.name, history)
        };
        self.finish_connect(job).await;
    }

    fn set_deferred(&self, state: &State, udid: &str, is_deferred: bool) {
        let changed = {
            let mut deferred = locked(&self.deferred);
            if is_deferred { deferred.insert(udid.to_owned()) } else { deferred.remove(udid) }
        };
        if changed && let Some(on_change) = &state.on_deferred_change {
            on_change();
        }
    }
}
