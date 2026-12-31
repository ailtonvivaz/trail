use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use futures_util::future::FutureExt;
use tokio::sync::Notify;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, EventSender, EventStream, RuntimeClock, TrailErrorCode, TrailResult, event_stream};
use trail_device::{DeviceTransport, LocalNetworkIntent};

use super::fake_usbmuxd::{FakeMuxDevice, FakeUsbMuxdServer};
use super::{eventually, pause};
use crate::bonjour_browsing::{
    IosBonjourAdvertisement, IosBonjourBrowserEvent, IosBonjourBrowserState, IosBonjourBrowsing, IosServiceResolving,
};
use crate::direct_network_transport::{
    IosDirectNetworkFailure, IosDirectNetworkTransport, IosPresenceCallback, IosPresenceEvent, IosPresenceHandle,
};
use crate::local_network_path_watch::{IosLocalNetworkPathVerdict, IosLocalNetworkPathWatching};
use crate::locked;
use crate::network_discovery::{IosLocalNetworkAccess, IosNetworkDiscovery, IosNetworkDiscoveryDependencies};
use crate::network_heartbeat_lease::{IosHeartbeatReleaseHandler, IosNetworkHeartbeatHold, IosNetworkHeartbeatLease};
use crate::pairing_auth_tag::IosPairingAuthTag;
use crate::presence_monitor::IosDevicePresenceMonitor;
use crate::usbmuxd_client::{IosPairRecord, IosPairRecordReading, UsbMuxdClient};

const PHONE: &str = "00008130-001A2B3C4D5E6F78";
const HOST_ID: &str = "8DA9C676-A19B-5D3C-44FD-8E3CF6B2BB6C";
const IDENTIFIER: &str = "971DC496-F4A5-48D1-A648-7AFA0FD06B87";
const NEXT_IDENTIFIER: &str = "94CD2416-573D-4925-AAAE-23F9DAE6E84F";
const ADDRESS: &str = "192.168.0.7";

#[derive(Default)]
struct FakeBrowser {
    events: Mutex<Option<EventSender<IosBonjourBrowserEvent>>>,
    starts: AtomicUsize,
    started: Notify,
}

impl FakeBrowser {
    fn is_started(&self) -> bool {
        locked(&self.events).is_some()
    }

    fn starts(&self) -> usize {
        self.starts.load(Ordering::SeqCst)
    }

    fn emit(&self, event: IosBonjourBrowserEvent) {
        if let Some(events) = &*locked(&self.events) {
            events.send(event);
        }
    }

    fn state(&self, state: IosBonjourBrowserState) {
        self.emit(IosBonjourBrowserEvent::State(state));
    }
}

impl IosBonjourBrowsing for FakeBrowser {
    fn start(&self) -> EventStream<IosBonjourBrowserEvent> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        *locked(&self.events) = Some(sender);
        self.starts.fetch_add(1, Ordering::SeqCst);
        self.started.notify_one();
        stream
    }

    fn stop(&self) {
        if let Some(events) = locked(&self.events).take() {
            events.finish();
        }
    }
}

#[derive(Default)]
struct FakeResolver {
    addresses: Mutex<HashMap<String, String>>,
    resolved: AtomicUsize,
}

#[async_trait]
impl IosServiceResolving for FakeResolver {
    async fn resolve_ipv4(&self, advertisement: &IosBonjourAdvertisement) -> Option<String> {
        self.resolved.fetch_add(1, Ordering::SeqCst);
        locked(&self.addresses).get(&advertisement.name).cloned()
    }
}

struct FakeHandle {
    on_event: IosPresenceCallback,
    closed: AtomicBool,
}

impl FakeHandle {
    fn alive(&self) {
        (self.on_event)(IosPresenceEvent::Alive { interval_seconds: 10 });
    }

    fn lost(&self, reason: &str) {
        (self.on_event)(IosPresenceEvent::Lost { reason: reason.to_owned(), message: String::new() });
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }
}

impl IosPresenceHandle for FakeHandle {
    fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
    }
}

#[derive(Default)]
struct FakeTransport {
    endpoints: Mutex<Vec<(String, String, Vec<u8>)>>,
    cleared: Mutex<Vec<String>>,
    handles: Mutex<Vec<Arc<FakeHandle>>>,
    fail_open: AtomicBool,
    presence_opened: Notify,
}

impl FakeTransport {
    fn opened(&self) -> usize {
        locked(&self.handles).len()
    }

    fn handle(&self, index: usize) -> Arc<FakeHandle> {
        locked(&self.handles)[index].clone()
    }
}

impl IosDirectNetworkTransport for FakeTransport {
    fn set_endpoint(&self, udid: &str, ip: &str, pair_record: &[u8]) -> Result<(), IosDirectNetworkFailure> {
        locked(&self.endpoints).push((udid.to_owned(), ip.to_owned(), pair_record.to_vec()));
        Ok(())
    }

    fn clear_endpoint(&self, udid: &str) {
        locked(&self.cleared).push(udid.to_owned());
    }

    fn open_presence(
        &self,
        _udid: &str,
        on_event: IosPresenceCallback,
    ) -> Result<Arc<dyn IosPresenceHandle>, IosDirectNetworkFailure> {
        if self.fail_open.load(Ordering::SeqCst) {
            return Err(IosDirectNetworkFailure::new("not on the network"));
        }
        let handle = Arc::new(FakeHandle { on_event, closed: AtomicBool::new(false) });
        locked(&self.handles).push(handle.clone());
        self.presence_opened.notify_one();
        Ok(handle)
    }
}

#[derive(Default)]
struct FakePairRecords {
    records: Mutex<HashMap<String, IosPairRecord>>,
    reads: AtomicUsize,
}

impl FakePairRecords {
    fn set(&self, udid: &str, host_id: &str) {
        let record = IosPairRecord::new(format!("plist-{host_id}").into_bytes(), host_id);
        locked(&self.records).insert(udid.to_owned(), record);
    }

    fn reads(&self) -> usize {
        self.reads.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl IosPairRecordReading for FakePairRecords {
    async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>> {
        self.reads.fetch_add(1, Ordering::SeqCst);
        Ok(locked(&self.records).get(udid).cloned())
    }
}

#[derive(Default)]
struct LeaseState {
    held_externally: HashSet<String>,
    active_holds: usize,
    changes: Vec<EventSender<()>>,
    release_handler: Option<IosHeartbeatReleaseHandler>,
}

#[derive(Default)]
struct FakeHeartbeatLease {
    state: Arc<Mutex<LeaseState>>,
    blocked: Notify,
}

impl FakeHeartbeatLease {
    fn set_held_externally(&self, held: bool) {
        let mut state = locked(&self.state);
        if held {
            state.held_externally.insert(PHONE.to_owned());
        } else {
            state.held_externally.remove(PHONE);
        }
        for change in &state.changes {
            change.send(());
        }
    }

    fn request_surrender(&self, current: bool) {
        let handler = locked(&self.state).release_handler.clone();
        if let Some(handler) = handler {
            handler(PHONE, &|| current);
        }
    }

    fn active_count(&self) -> usize {
        locked(&self.state).active_holds
    }
}

struct FakeHold {
    state: Arc<Mutex<LeaseState>>,
    released: AtomicBool,
}

impl IosNetworkHeartbeatHold for FakeHold {
    fn release(&self) {
        if !self.released.swap(true, Ordering::SeqCst) {
            locked(&self.state).active_holds -= 1;
        }
    }
}

impl IosNetworkHeartbeatLease for FakeHeartbeatLease {
    fn acquire(&self, udid: &str) -> Option<Arc<dyn IosNetworkHeartbeatHold>> {
        let mut state = locked(&self.state);
        if state.held_externally.contains(udid) {
            self.blocked.notify_waiters();
            return None;
        }
        state.active_holds += 1;
        Some(Arc::new(FakeHold { state: self.state.clone(), released: AtomicBool::new(false) }))
    }

    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        locked(&self.state).changes.push(sender);
        stream
    }

    fn watch_release_requests(&self, release: IosHeartbeatReleaseHandler) {
        locked(&self.state).release_handler = Some(release);
    }
}

#[derive(Default)]
struct FakePathWatch {
    verdicts: Mutex<Option<EventSender<IosLocalNetworkPathVerdict>>>,
    watches: AtomicUsize,
    terminated: Arc<AtomicUsize>,
}

impl FakePathWatch {
    fn count(&self) -> usize {
        self.watches.load(Ordering::SeqCst)
    }

    fn terminated(&self) -> usize {
        self.terminated.load(Ordering::SeqCst)
    }

    fn emit(&self, verdict: IosLocalNetworkPathVerdict) {
        if let Some(verdicts) = &*locked(&self.verdicts) {
            verdicts.send(verdict);
        }
    }
}

impl IosLocalNetworkPathWatching for FakePathWatch {
    fn watch(&self) -> EventStream<IosLocalNetworkPathVerdict> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let terminated = self.terminated.clone();
        sender.on_termination(move |_| {
            terminated.fetch_add(1, Ordering::SeqCst);
        });
        *locked(&self.verdicts) = Some(sender);
        self.watches.fetch_add(1, Ordering::SeqCst);
        stream
    }
}

#[derive(Default)]
struct Changes {
    events: Mutex<Vec<String>>,
    deferred: AtomicUsize,
    access: AtomicUsize,
}

struct Rig {
    browser: Arc<FakeBrowser>,
    resolver: Arc<FakeResolver>,
    transport: Arc<FakeTransport>,
    pair_records: Arc<FakePairRecords>,
    lease: Arc<FakeHeartbeatLease>,
    path_watch: Arc<FakePathWatch>,
    changes: Arc<Changes>,
    discovery: IosNetworkDiscovery,
}

impl Rig {
    fn new() -> Self {
        Self::with(&[PHONE], Duration::from_secs(3600))
    }

    fn with(known: &[&str], retry_delay: Duration) -> Self {
        Self::adjusted(known, |dependencies| dependencies.retry_delay = Arc::new(move |_| retry_delay))
    }

    /// The product's own waits, on `clock`.
    fn on(clock: &Arc<FakeRuntimeClock>) -> Self {
        Self::adjusted(&[PHONE], |dependencies| dependencies.clock = clock.clone())
    }

    fn adjusted(known: &[&str], adjust: impl FnOnce(&mut IosNetworkDiscoveryDependencies)) -> Self {
        let browser = Arc::new(FakeBrowser::default());
        let resolver = Arc::new(FakeResolver::default());
        let transport = Arc::new(FakeTransport::default());
        let pair_records = Arc::new(FakePairRecords::default());
        let lease = Arc::new(FakeHeartbeatLease::default());
        let path_watch = Arc::new(FakePathWatch::default());
        pair_records.set(PHONE, HOST_ID);
        locked(&resolver.addresses).insert("iPhone".to_owned(), ADDRESS.to_owned());
        let mut dependencies = IosNetworkDiscoveryDependencies::with_network(
            transport.clone(),
            pair_records.clone(),
            browser.clone(),
            resolver.clone(),
            path_watch.clone(),
        );
        let known: Vec<String> = known.iter().map(|udid| (*udid).to_owned()).collect();
        dependencies.known_udids = Arc::new(move || {
            let known = known.clone();
            async move { known }.boxed()
        });
        dependencies.heartbeat_lease = lease.clone();
        dependencies.browser_restart_delay = Arc::new(|_| Duration::from_millis(10));
        adjust(&mut dependencies);
        let discovery = IosNetworkDiscovery::new(dependencies);
        let changes = Arc::new(Changes::default());
        Self { browser, resolver, transport, pair_records, lease, path_watch, changes, discovery }
    }

    async fn start(&self) {
        let (events, deferred, access) = (self.changes.clone(), self.changes.clone(), self.changes.clone());
        self.discovery
            .start(
                Arc::new(move |udid, address| {
                    locked(&events.events).push(format!("{udid}={}", address.as_deref().unwrap_or("gone")));
                }),
                Some(Arc::new(move || {
                    deferred.deferred.fetch_add(1, Ordering::SeqCst);
                })),
                Some(Arc::new(move || {
                    access.access.fetch_add(1, Ordering::SeqCst);
                })),
            )
            .await;
    }

    fn events(&self) -> Vec<String> {
        locked(&self.changes.events).clone()
    }

    fn access(&self) -> IosLocalNetworkAccess {
        self.discovery.local_network_access()
    }

    fn loss(&self) -> Option<String> {
        self.discovery.last_loss_reason(PHONE)
    }

    /// Starts and advertises the phone, and waits for its heartbeat to open.
    async fn start_and_open(&self) {
        self.start().await;
        self.added(advertisement(IDENTIFIER));
        assert!(eventually(|| self.transport.opened() == 1).await);
    }

    /// The phone answers its heartbeat and the connection dies at once.
    fn die_young(&self, index: usize) {
        self.transport.handle(index).alive();
        self.transport.handle(index).lost("connection");
    }

    /// Waits until the discovery took in every browser event so far: a stranger behind them makes it
    /// read the records again.
    async fn settle_browser(&self, identifier: &str) {
        let reads = self.pair_records.reads();
        self.added(advertisement_of("Other", identifier, "ffffffff-ffff-ffff-ffff-ffffffffffff"));
        assert!(eventually(|| self.pair_records.reads() > reads).await);
    }

    fn added(&self, advertisement: IosBonjourAdvertisement) {
        self.browser.emit(IosBonjourBrowserEvent::Added(advertisement));
    }

    fn changed(&self, advertisement: IosBonjourAdvertisement) {
        self.browser.emit(IosBonjourBrowserEvent::Changed(advertisement));
    }

    fn removed(&self) {
        self.browser.emit(IosBonjourBrowserEvent::Removed { name: "iPhone".to_owned() });
    }
}

fn advertisement_of(name: &str, identifier: &str, host_id: &str) -> IosBonjourAdvertisement {
    let tag = STANDARD.encode(IosPairingAuthTag::derive(host_id, identifier));
    IosBonjourAdvertisement::new(name, identifier, vec!["garbage".to_owned(), tag])
}

fn advertisement(identifier: &str) -> IosBonjourAdvertisement {
    advertisement_of("iPhone", identifier, HOST_ID)
}

fn present() -> String {
    format!("{PHONE}={ADDRESS}")
}

fn gone() -> String {
    format!("{PHONE}=gone")
}

#[tokio::test]
async fn a_matching_advertisement_opens_the_heartbeat_and_alive_reports_the_phone() {
    let rig = Rig::new();
    rig.start_and_open().await;
    assert_eq!(
        *locked(&rig.transport.endpoints),
        [(PHONE.to_owned(), ADDRESS.to_owned(), format!("plist-{HOST_ID}").into_bytes())]
    );
    // Not present until the phone answers the heartbeat.
    assert!(rig.events().is_empty());
    rig.transport.handle(0).alive();
    assert!(eventually(|| rig.events() == [present()]).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn lost_reports_the_phone_gone_and_waits_for_the_advertisement_to_change() {
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.transport.handle(0).alive();
    assert!(eventually(|| rig.events().len() == 1).await);

    rig.transport.handle(0).lost("timeout");
    assert!(eventually(|| rig.events() == [present(), gone()]).await);
    assert!(eventually(|| rig.transport.handle(0).is_closed()).await);
    assert_eq!(*locked(&rig.transport.cleared), [PHONE]);
    assert_eq!(rig.loss().as_deref(), Some("timeout"));
    assert_eq!(rig.transport.opened(), 1);

    rig.changed(advertisement(NEXT_IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 2).await);
    rig.transport.handle(1).alive();
    assert!(eventually(|| rig.events().len() == 3).await);
    assert_eq!(rig.loss(), None);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_lost_heartbeat_is_retried_only_while_the_phone_stays_advertised() {
    let rig = Rig::with(&[PHONE], Duration::from_millis(30));
    rig.start_and_open().await;
    rig.transport.handle(0).lost("sleepy");
    assert!(eventually(|| rig.transport.opened() == 2).await);
    // A phone that was never alive is not reported gone.
    assert!(rig.events().is_empty());

    rig.removed();
    rig.transport.handle(1).lost("timeout");
    pause(200).await;
    assert_eq!(rig.transport.opened(), 2);
    rig.discovery.stop().await;
}

const SECOND: u64 = 1_000_000_000;

#[tokio::test]
async fn connections_that_die_young_wait_longer_each_time_and_a_stable_one_starts_over() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let rig = Rig::on(&clock);
    rig.start_and_open().await;

    for (index, wait) in [5, 10, 20, 40, 60, 60].into_iter().enumerate() {
        rig.die_young(index);
        let due = clock.now() + wait * SECOND;
        clock.wait_for_sleep_until(due).await;
        if index > 0 {
            // It comes back on Bonjour at once: the wait stands.
            rig.changed(advertisement(IDENTIFIER));
            rig.settle_browser(&format!("stranger-{index}")).await;
        }
        assert_eq!(rig.transport.opened(), index + 1);
        clock.advance_to(due);
        assert!(eventually(|| rig.transport.opened() == index + 2).await);
    }

    rig.transport.handle(6).alive();
    assert!(eventually(|| rig.events().len() == 13).await);
    clock.advance_by(30 * SECOND);
    rig.transport.handle(6).lost("timeout");
    clock.advance_to_sleep_until(clock.now() + 5 * SECOND).await;
    assert!(eventually(|| rig.transport.opened() == 8).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_phone_that_takes_its_advertisement_away_between_short_connections_waits_all_the_same() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let rig = Rig::on(&clock);
    rig.start_and_open().await;

    rig.die_young(0);
    clock.wait_for_sleep_until(clock.now() + 5 * SECOND).await;
    // The first one may be a phone that slept and woke up: it is taken at once.
    rig.removed();
    rig.added(advertisement(IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 2).await);

    rig.die_young(1);
    let due = clock.now() + 10 * SECOND;
    clock.wait_for_sleep_until(due).await;
    rig.removed();
    rig.added(advertisement(IDENTIFIER));
    rig.settle_browser("stranger").await;
    assert_eq!(rig.transport.opened(), 2);

    clock.advance_to(due);
    assert!(eventually(|| rig.transport.opened() == 3).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_heartbeat_that_cannot_open_backs_off_and_an_unresolved_service_is_not_opened() {
    let rig = Rig::with(&[PHONE], Duration::from_millis(30));
    locked(&rig.resolver.addresses).clear();
    rig.start().await;
    rig.added(advertisement(IDENTIFIER));
    assert!(eventually(|| rig.resolver.resolved.load(Ordering::SeqCst) >= 2).await);
    assert_eq!(rig.transport.opened(), 0);
    assert_eq!(rig.loss().as_deref(), Some("unresolved"));

    rig.transport.fail_open.store(true, Ordering::SeqCst);
    locked(&rig.resolver.addresses).insert("iPhone".to_owned(), ADDRESS.to_owned());
    assert!(eventually(|| rig.loss().as_deref() == Some("open")).await);
    rig.transport.fail_open.store(false, Ordering::SeqCst);
    assert!(eventually(|| rig.transport.opened() >= 1).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn an_advertisement_that_matches_nothing_refreshes_the_records_once() {
    let rig = Rig::new();
    // The phone was re-paired: the cached HostID is old.
    rig.pair_records.set(PHONE, "00000000-0000-0000-0000-000000000000");
    rig.start().await;
    assert!(eventually(|| rig.pair_records.reads() == 1).await);
    let fresh = "11111111-2222-3333-4444-555555555555";
    rig.pair_records.set(PHONE, fresh);
    let reads = rig.pair_records.reads();

    rig.added(advertisement_of("iPhone", IDENTIFIER, fresh));
    assert!(eventually(|| rig.transport.opened() == 1).await);
    assert_eq!(rig.pair_records.reads(), reads + 1);

    // A stranger's advertisement: one refresh for its identifier, not one per repeat.
    let stranger =
        advertisement_of("Other", "EA3391D0-0AF8-47C6-BF1E-E9004D532627", "ffffffff-ffff-ffff-ffff-ffffffffffff");
    rig.added(stranger.clone());
    assert!(eventually(|| rig.pair_records.reads() == reads + 2).await);
    rig.changed(stranger.clone());
    rig.changed(stranger);
    pause(100).await;
    assert_eq!(rig.pair_records.reads(), reads + 2);
    assert_eq!(rig.transport.opened(), 1);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_candidate_that_shows_up_after_the_advertisement_is_matched() {
    let rig = Rig::with(&[], Duration::from_secs(3600));
    rig.start().await;
    rig.added(advertisement(IDENTIFIER));
    pause(50).await;
    assert_eq!(rig.transport.opened(), 0);
    rig.discovery.add_candidates(vec![PHONE.to_owned(), "not-a-udid".to_owned()]).await;
    assert!(eventually(|| rig.transport.opened() == 1).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_local_network_denial_is_recorded_and_cleared_when_the_browser_is_ready() {
    let rig = Rig::new();
    rig.start().await;
    assert_eq!(rig.access(), IosLocalNetworkAccess::Unknown);
    rig.browser.state(IosBonjourBrowserState::LocalNetworkDenied);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Denied).await);
    rig.browser.state(IosBonjourBrowserState::Ready);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Available).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_timeout_opens_the_path_watch_and_a_sleepy_loss_does_not() {
    let rig = Rig::with(&[PHONE], Duration::from_secs(30));
    rig.start_and_open().await;
    rig.transport.handle(0).lost("sleepy");
    pause(100).await;
    assert_eq!(rig.path_watch.count(), 0);

    rig.changed(advertisement(NEXT_IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 2).await);
    rig.transport.handle(1).lost("timeout");
    assert!(eventually(|| rig.path_watch.count() == 1).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_denied_path_sets_the_access_and_stops_the_retries() {
    let rig = Rig::with(&[PHONE], Duration::from_millis(150));
    rig.start_and_open().await;
    rig.transport.handle(0).lost("unreachable");
    assert!(eventually(|| rig.path_watch.count() == 1).await);
    assert_eq!(rig.loss().as_deref(), Some("unreachable"));

    rig.path_watch.emit(IosLocalNetworkPathVerdict::Denied);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Denied).await);
    assert!(eventually(|| rig.changes.access.load(Ordering::SeqCst) == 1).await);
    let opened = rig.transport.opened();
    pause(400).await;
    assert_eq!(rig.transport.opened(), opened);

    // A second unreachable loss opens neither a second watch nor a retry.
    rig.changed(advertisement(NEXT_IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == opened + 1).await);
    rig.transport.handle(opened).lost("unreachable");
    pause(400).await;
    assert_eq!(rig.path_watch.count(), 1);
    assert_eq!(rig.transport.opened(), opened + 1);

    // The browser being ready does not hide the denial the path watch reported.
    rig.browser.state(IosBonjourBrowserState::Ready);
    pause(100).await;
    assert_eq!(rig.access(), IosLocalNetworkAccess::Denied);
    rig.discovery.stop().await;
    assert!(eventually(|| rig.path_watch.terminated() == 1).await);
}

#[tokio::test]
async fn allowed_after_a_denial_reconnects_the_waiting_phone_at_once() {
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.transport.handle(0).lost("unreachable");
    assert!(eventually(|| rig.path_watch.count() == 1).await);
    rig.path_watch.emit(IosLocalNetworkPathVerdict::Denied);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Denied).await);
    assert_eq!(rig.transport.opened(), 1);

    rig.path_watch.emit(IosLocalNetworkPathVerdict::Allowed);
    assert!(eventually(|| rig.transport.opened() == 2).await);
    assert_eq!(rig.access(), IosLocalNetworkAccess::Available);
    assert!(eventually(|| rig.changes.access.load(Ordering::SeqCst) == 2).await);
    assert!(eventually(|| rig.path_watch.terminated() == 1).await);
    rig.transport.handle(1).alive();
    assert!(eventually(|| rig.events() == [present()]).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn allowed_with_no_denial_seen_only_closes_the_watch() {
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.transport.handle(0).lost("unreachable");
    assert!(eventually(|| rig.path_watch.count() == 1).await);
    rig.path_watch.emit(IosLocalNetworkPathVerdict::Allowed);
    assert!(eventually(|| rig.path_watch.terminated() == 1).await);
    pause(100).await;
    assert_eq!(rig.transport.opened(), 1);
    assert_eq!(rig.access(), IosLocalNetworkAccess::Unknown);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_browser_denied_from_the_start_is_restarted_on_the_grant() {
    let rig = Rig::new();
    rig.start().await;
    assert!(eventually(|| rig.browser.starts() == 1).await);
    rig.browser.state(IosBonjourBrowserState::LocalNetworkDenied);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Denied).await);
    assert!(eventually(|| rig.path_watch.count() == 1).await);

    // A first `allowed` before the watch saw the denial is not a grant.
    rig.path_watch.emit(IosLocalNetworkPathVerdict::Allowed);
    pause(100).await;
    assert_eq!(rig.browser.starts(), 1);
    assert_eq!(rig.access(), IosLocalNetworkAccess::Denied);

    rig.path_watch.emit(IosLocalNetworkPathVerdict::Denied);
    rig.path_watch.emit(IosLocalNetworkPathVerdict::Allowed);
    assert!(eventually(|| rig.access() == IosLocalNetworkAccess::Available).await);
    assert!(eventually(|| rig.browser.starts() == 2 && rig.browser.is_started()).await);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_browser_that_fails_for_good_is_replaced_and_what_it_found_stays() {
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.browser.state(IosBonjourBrowserState::Terminated("POSIX 50".to_owned()));
    assert!(eventually(|| rig.browser.starts() == 2 && rig.browser.is_started()).await);
    assert!(!rig.transport.handle(0).is_closed());
    rig.discovery.stop().await;
}

#[tokio::test]
async fn stop_closes_every_heartbeat_and_clears_the_endpoints() {
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.transport.handle(0).alive();
    assert!(eventually(|| rig.events().len() == 1).await);
    rig.discovery.stop().await;
    assert!(eventually(|| rig.transport.handle(0).is_closed()).await);
    assert_eq!(*locked(&rig.transport.cleared), [PHONE]);
    // Nothing is reported after the stop.
    rig.transport.handle(0).lost("connection");
    pause(50).await;
    assert_eq!(rig.events().len(), 1);
}

fn monitor(server: &FakeUsbMuxdServer, rig: &Rig, intent: Arc<LocalNetworkIntent>) -> IosDevicePresenceMonitor {
    IosDevicePresenceMonitor::new(
        UsbMuxdClient::new(server.path.clone()),
        Duration::from_millis(20),
        IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
        Some(rig.discovery.clone()),
        intent,
    )
}

#[tokio::test]
async fn without_the_wifi_gesture_the_monitor_never_browses() {
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::network(2, PHONE)]);
    let rig = Rig::new();
    let intent = Arc::new(LocalNetworkIntent::default());
    let monitor = monitor(&server, &rig, intent.clone());

    assert!(monitor.current_devices().await.unwrap().is_empty());
    let _changes = monitor.changes();
    pause(100).await;
    assert_eq!(rig.browser.starts(), 0, "no browse, so no Local Network prompt");

    intent.grant();
    assert!(eventually(|| rig.browser.is_started()).await);
    rig.added(advertisement(IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 1).await, "the usbmuxd candidate is offered after the gesture");
    monitor.stop();
}

#[tokio::test]
async fn the_monitor_publishes_the_direct_presence_and_offers_usbmuxd_network_entries_as_candidates() {
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::network(2, PHONE)]);
    let rig = Rig::with(&[], Duration::from_secs(3600));
    let monitor = monitor(&server, &rig, Arc::new(LocalNetworkIntent::new(true)));

    // usbmuxd lists the phone only over the network: not present, but a candidate.
    assert!(monitor.current_devices().await.unwrap().is_empty());
    let mut signals = monitor.changes();
    assert!(eventually(|| rig.browser.is_started()).await);
    rig.added(advertisement(IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 1).await);
    rig.transport.handle(0).alive();
    signals.next().await;
    let devices = monitor.current_devices().await.unwrap();
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].transports, [DeviceTransport::Network]);
    assert_eq!(devices[0].network_address.as_deref(), Some(ADDRESS));
    let generation = devices[0].attach_generation;

    rig.transport.handle(0).lost("refused");
    signals.next().await;
    assert!(monitor.current_devices().await.unwrap().is_empty());

    rig.changed(advertisement(NEXT_IDENTIFIER));
    assert!(eventually(|| rig.transport.opened() == 2).await);
    rig.transport.handle(1).alive();
    signals.next().await;
    let again = monitor.current_devices().await.unwrap();
    assert_eq!(again.len(), 1);
    assert_ne!(again[0].attach_generation, generation);

    monitor.stop();
    assert!(eventually(|| rig.transport.handle(1).is_closed()).await);
}

async fn deferred_phone(server: &FakeUsbMuxdServer, rig: &Rig) -> IosDevicePresenceMonitor {
    rig.lease.set_held_externally(true);
    let monitor = monitor(server, rig, Arc::new(LocalNetworkIntent::new(true)));
    monitor.current_devices().await.unwrap();
    let mut changes = monitor.changes();
    tokio::time::timeout(Duration::from_secs(5), rig.browser.started.notified()).await.unwrap();
    rig.added(advertisement(IDENTIFIER));
    tokio::time::timeout(Duration::from_secs(5), changes.next()).await.unwrap().unwrap();
    assert_eq!(monitor.deferred_network_udids(), HashSet::from([PHONE.to_owned()]));
    monitor
}

#[tokio::test]
async fn a_held_lease_handoff_waits_for_the_first_live_heartbeat() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::network(2, PHONE)]);
    let rig = Rig::new();
    let monitor = deferred_phone(&server, &rig).await;
    assert!(monitor.current_devices().await.unwrap().is_empty());
    let waiting = monitor.wait_for_network_handoff(PHONE);
    tokio::pin!(waiting);
    assert!(futures_util::poll!(&mut waiting).is_pending());

    // The last directory event precedes the unlock, which emits no event of its own.
    let blocked = rig.lease.blocked.notified();
    rig.lease.set_held_externally(true);
    tokio::time::timeout(Duration::from_secs(5), blocked).await.unwrap();
    locked(&rig.lease.state).held_externally.remove(PHONE);
    tokio::time::pause();
    tokio::select! {
        opened = tokio::time::timeout(Duration::from_secs(5), rig.transport.presence_opened.notified()) => {
            opened.expect("the free lease to be acquired");
        }
        result = &mut waiting => panic!("handoff ended before the phone answered: {result:?}"),
    }
    assert!(futures_util::poll!(&mut waiting).is_pending());
    rig.transport.handle(0).alive();
    tokio::time::timeout(Duration::from_secs(5), waiting).await.unwrap().unwrap();
    let devices = monitor.current_devices().await.unwrap();
    assert_eq!(devices[0].network_address.as_deref(), Some(ADDRESS));
    monitor.stop();
}

#[tokio::test]
async fn a_held_lease_does_not_delay_an_attached_usb_device() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::usb(2, PHONE)]);
    let rig = Rig::new();
    let monitor = deferred_phone(&server, &rig).await;
    assert_eq!(monitor.wait_for_network_handoff(PHONE).now_or_never(), Some(Ok(())));
    assert_eq!(rig.transport.opened(), 0);
    monitor.stop();
}

#[tokio::test]
async fn a_held_lease_that_does_not_move_reports_a_retryable_timeout() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::network(2, PHONE)]);
    let rig = Rig::new();
    let monitor = deferred_phone(&server, &rig).await;
    tokio::time::pause();
    let waiting = monitor.wait_for_network_handoff(PHONE);
    tokio::pin!(waiting);
    assert!(futures_util::poll!(&mut waiting).is_pending());
    tokio::time::advance(Duration::from_secs(10)).await;
    let error = waiting.await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
    assert_eq!(rig.transport.opened(), 0);
    monitor.stop();
}

#[tokio::test]
async fn mobile_identity_resolves_only_a_current_paired_advertisement_without_taking_the_heartbeat() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/117
    let rig = Rig::new();
    rig.lease.set_held_externally(true);
    rig.start().await;
    rig.added(advertisement(IDENTIFIER));
    rig.settle_browser(NEXT_IDENTIFIER).await;
    assert_eq!(rig.discovery.advertised_address(PHONE).await.as_deref(), Some(ADDRESS));
    assert_eq!(rig.discovery.advertised_address("another").await, None);
    assert_eq!(rig.discovery.deferred_udids(), HashSet::from([PHONE.to_owned()]));
    assert_eq!(rig.transport.opened(), 0);
    assert_eq!(rig.lease.active_count(), 0);
    assert!(rig.events().is_empty());
    rig.removed();
    rig.settle_browser(IDENTIFIER).await;
    assert_eq!(rig.discovery.advertised_address(PHONE).await, None);
    rig.discovery.stop().await;
}

#[tokio::test]
async fn a_held_lease_keeps_bonjour_passive_until_it_frees() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let rig = Rig::new();
    rig.lease.set_held_externally(true);
    rig.start().await;

    rig.added(advertisement(IDENTIFIER));
    assert!(eventually(|| rig.discovery.deferred_udids() == HashSet::from([PHONE.to_owned()])).await);
    assert_eq!(rig.transport.opened(), 0);
    assert_eq!(rig.resolver.resolved.load(Ordering::SeqCst), 0);
    assert_eq!(rig.changes.deferred.load(Ordering::SeqCst), 1);

    rig.lease.set_held_externally(false);
    assert!(eventually(|| rig.transport.opened() == 1).await);
    // A Session can ask for the phone before the new heartbeat has answered.
    assert_eq!(rig.discovery.deferred_udids(), HashSet::from([PHONE.to_owned()]));
    assert_eq!(rig.lease.active_count(), 1);
    rig.transport.handle(0).alive();
    assert!(eventually(|| rig.events() == [present()]).await);
    assert!(rig.discovery.deferred_udids().is_empty());

    rig.discovery.stop().await;
    assert!(eventually(|| rig.lease.active_count() == 0).await);
}

#[tokio::test]
async fn surrendering_a_heartbeat_releases_the_lease_and_stays_deferred_while_advertised() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let rig = Rig::new();
    rig.start_and_open().await;
    rig.transport.handle(0).alive();
    assert!(eventually(|| rig.events() == [present()]).await);
    assert_eq!(rig.lease.active_count(), 1);

    rig.lease.set_held_externally(true);
    rig.lease.request_surrender(false);
    assert_eq!(rig.events(), [present()]);
    assert_eq!(rig.lease.active_count(), 1);
    rig.lease.request_surrender(true);
    assert!(eventually(|| rig.transport.handle(0).is_closed() && rig.lease.active_count() == 0).await);
    assert_eq!(rig.events(), [present(), gone()]);
    assert_eq!(rig.discovery.deferred_udids(), HashSet::from([PHONE.to_owned()]));

    rig.removed();
    assert!(eventually(|| rig.discovery.deferred_udids().is_empty()).await);
    rig.discovery.stop().await;
}

#[test]
fn txt_entries_are_read_by_length() {
    let entries = crate::bonjour_browsing::txt_entries(b"\x0cidentifier=a\x09authTag=b\x02no\x0cidentifier=c\xff");
    assert_eq!(entries.get("identifier").map(String::as_str), Some("a"));
    assert_eq!(entries.get("authTag").map(String::as_str), Some("b"));
    assert_eq!(entries.len(), 2);
}
