//! Keeps the picture of reachable devices current and tells the catalog when it changed: USB from
//! the usbmuxd `Listen` stream, the network from the direct discovery (heartbeat presence, no
//! usbmuxd). Nothing runs until the first `current_devices()` or `changes()`; the listener survives
//! usbmuxd restarts (it reconnects and re-reads the snapshot) and everything stops with `stop()`.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;

use tokio::task::JoinHandle;
use tokio::time::Instant;
use trail_base::{
    Buffering, EventSender, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{DeviceTransport, LocalNetworkIntent};
use trail_logging::{Area, LogValue, Logger};

use crate::device_registry::{IosDeviceRegistry, IosPresentDevice};
use crate::locked;
use crate::network_discovery::{IosLocalNetworkAccess, IosNetworkDiscovery};
use crate::usbmuxd_client::{UsbMuxdClient, UsbMuxdDevice, UsbMuxdEvent};

static LOG: Logger = Logger::new(Area::Ios, "device-presence");

#[derive(Default)]
struct State {
    registry: IosDeviceRegistry,
    is_synced: bool,
    listener: Option<OwnedTask<()>>,
    subscribers: HashMap<u64, EventSender<()>>,
    next_subscriber: u64,
    discovery_started: bool,
    /// Waits for the user's Local Network gesture, then starts the discovery (`None` once started or
    /// when it is not waiting).
    intent_watch: Option<OwnedTask<()>>,
    /// The last discovery start/stop, so a stop and a restart run in order.
    discovery_operations: Option<JoinHandle<()>>,
    /// Per-UDID window during which a USB detach and reattach is expected (macOS CMIO USB Config
    /// 4↔5).
    expected_usb_reenumeration_until: HashMap<String, Instant>,
    /// Active detach-absorption grace timers by UDID, cancelled as soon as USB re-attaches.
    deferred_usb_detaches: HashMap<String, OwnedTask<()>>,
}

impl State {
    /// Whether a re-enumeration of `udid` is expected now; forgets a window that passed.
    fn expects_reenumeration(&mut self, udid: &str, now: Instant) -> bool {
        let Some(deadline) = self.expected_usb_reenumeration_until.get(udid) else { return false };
        if now < *deadline {
            return true;
        }
        self.expected_usb_reenumeration_until.remove(udid);
        false
    }

    fn signal(&self) {
        for subscriber in self.subscribers.values() {
            subscriber.send(());
        }
    }

    /// Mutates the registry and signals the subscribers when the merged view changed.
    fn publish(&mut self, mutate: impl FnOnce(&mut IosDeviceRegistry)) {
        let before = self.registry.devices();
        mutate(&mut self.registry);
        if self.registry.devices() != before {
            self.signal();
        }
    }
}

struct Inner {
    client: UsbMuxdClient,
    reconnect_delay: Duration,
    usb_reenumeration_grace: Duration,
    /// The direct network path; `None` where the device library is absent (no Wi-Fi presence then).
    discovery: Option<IosNetworkDiscovery>,
    /// The discovery browses Bonjour, which asks for Local Network: it starts only after the user's
    /// gesture.
    local_network: Arc<LocalNetworkIntent>,
    state: Arc<Mutex<State>>,
}

pub struct IosDevicePresenceMonitor {
    inner: Arc<Inner>,
}

impl IosDevicePresenceMonitor {
    pub const DEFAULT_RECONNECT_DELAY: Duration = Duration::from_secs(2);
    /// How long a USB detach during an expected CMIO configuration switch is held before publishing a
    /// genuine cable disconnect.
    pub const DEFAULT_USB_REENUMERATION_GRACE: Duration = Duration::from_millis(2500);

    pub fn new(
        client: UsbMuxdClient,
        reconnect_delay: Duration,
        usb_reenumeration_grace: Duration,
        discovery: Option<IosNetworkDiscovery>,
        local_network: Arc<LocalNetworkIntent>,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                client,
                reconnect_delay,
                usb_reenumeration_grace,
                discovery,
                local_network,
                state: Arc::default(),
            }),
        }
    }

    /// Marks `udid` as expecting a brief macOS USB configuration switch (e.g. iOS 26 CMIO Config
    /// 4↔5) within `window`. A USB detach during that window is held briefly so the UI never flashes
    /// "Disconnected" when the cable re-enumerates cleanly.
    pub fn expect_usb_reenumeration(&self, udid: &str, window: Duration) {
        let deadline = Instant::now() + window;
        let mut state = self.inner.state();
        let until = state.expected_usb_reenumeration_until.entry(udid.to_owned()).or_insert(deadline);
        *until = (*until).max(deadline);
    }

    /// True while `udid` is inside an expected USB re-enumeration window or absorbing a detach.
    pub fn is_expecting_usb_reenumeration(&self, udid: &str) -> bool {
        let now = Instant::now();
        let mut state = self.inner.state();
        state.deferred_usb_detaches.contains_key(udid) || state.expects_reenumeration(udid, now)
    }

    /// Whether the Local Network permission lets Trail see iPhones on Wi-Fi (`None` without the
    /// direct path).
    pub fn local_network_access(&self) -> Option<IosLocalNetworkAccess> {
        self.inner.discovery.as_ref().map(IosNetworkDiscovery::local_network_access)
    }

    /// Why the Wi-Fi heartbeat of `udid` last ended.
    pub fn network_loss_reason(&self, udid: &str) -> Option<String> {
        self.inner.discovery.as_ref()?.last_loss_reason(udid)
    }

    /// The app's reply belongs to this phone only while the cable still has the same mux ID.
    pub async fn mobile_usb_identity(&self, udid: &str) -> Option<[u8; 64]> {
        let mux = self.inner.state().registry.usb_mux_id(udid)?;
        let reply = self.inner.client.mobile_identity(mux).await.unwrap_or_else(|error| {
            LOG.debug("USB identity unavailable", &[("error", LogValue::error(&error))]);
            None
        });
        reply.filter(|_| self.inner.state().registry.usb_udid(mux) == Some(udid))
    }

    /// The address from a paired Bonjour advertisement, without opening a heartbeat.
    pub async fn advertised_address(&self, udid: &str) -> Option<String> {
        self.inner.discovery.as_ref()?.advertised_address(udid).await
    }

    /// Bonjour candidates waiting for another Trail's heartbeat or the first answer after handoff.
    pub fn deferred_network_udids(&self) -> HashSet<String> {
        self.inner.discovery.as_ref().map(IosNetworkDiscovery::deferred_udids).unwrap_or_default()
    }

    /// A Session has claimed the phone. A cable is usable at once. For a Wi-Fi-only phone,
    /// discovery must first take the lease and hear the phone answer on this Trail's connection.
    pub async fn wait_for_network_handoff(&self, udid: &str) -> TrailResult<()> {
        let Some(discovery) = &self.inner.discovery else { return Ok(()) };
        if !discovery.handoff_pending(udid) {
            return Ok(());
        }
        let mut changes = self.changes();
        // Closing the old socket can take five seconds. Keep one deadline across all signals.
        let deadline = Instant::now() + Duration::from_secs(10);
        // An unlock emits no directory event. Probe just this Session's lease, even if the last
        // event reached discovery before the previous holder unlocked it.
        let mut probe = tokio::time::interval(Duration::from_secs(1));
        probe.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        while discovery.handoff_pending(udid)
            && !self.inner.state().registry.devices().iter().any(|device| device.udid == udid)
        {
            if Instant::now() >= deadline {
                LOG.debug("Wi-Fi heartbeat handoff timed out", &[("device", LogValue::id(udid))]);
                return Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    "Timed out waiting for the device to connect over Wi-Fi. Try again.",
                )
                .retryable(true));
            }
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(deadline) => {}
                _ = probe.tick() => discovery.probe_handoff(udid),
                changed = changes.next() => {
                    if changed.is_none() {
                        break;
                    }
                }
            }
        }
        Ok(())
    }

    /// The devices reachable now. The first call reads a snapshot (and fails if usbmuxd cannot be
    /// reached); afterwards the listener keeps the answer current without touching the socket.
    pub async fn current_devices(&self) -> TrailResult<Vec<IosPresentDevice>> {
        let inner = &self.inner;
        let synced = inner.state().is_synced;
        if !synced {
            let snapshot = inner.client.list_devices().await?;
            {
                let mut state = inner.state();
                if !state.is_synced {
                    state.registry.replace_all(&snapshot);
                    state.is_synced = true;
                }
            }
            inner.offer_devices(&snapshot);
        }
        inner.ensure_listening();
        Ok(inner.state().registry.devices())
    }

    /// Asks usbmuxd for its device list right now, over the monitor's client (the Doctor's proof that
    /// usbmuxd answers; `current_devices()` serves from memory). Returns how many devices it lists.
    pub async fn probe_usb_muxd(&self) -> TrailResult<usize> {
        self.inner.client.probe().await
    }

    /// The devices the listener knows now, from memory only (never the socket); `None` until the
    /// first snapshot was read (and after `stop()`). While usbmuxd is gone it knows no device.
    pub fn known_devices(&self) -> Option<Vec<IosPresentDevice>> {
        let state = self.inner.state();
        state.is_synced.then(|| state.registry.devices())
    }

    /// A signal (latest-only) whenever a device appears, disappears or gains or loses a transport.
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = self.inner.state();
            state.next_subscriber += 1;
            let id = state.next_subscriber;
            state.subscribers.insert(id, sender.clone());
            id
        };
        let state = Arc::downgrade(&self.inner.state);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                // Dropped after the lock: dropping a sender touches its stream.
                let removed = locked(&state).subscribers.remove(&id);
                drop(removed);
            }
        });
        self.inner.ensure_listening();
        stream
    }

    pub fn stop(&self) {
        let subscribers = {
            let mut state = self.inner.state();
            state.intent_watch = None;
            state.listener = None;
            state.is_synced = false;
            state.registry = IosDeviceRegistry::new();
            state.expected_usb_reenumeration_until.clear();
            state.deferred_usb_detaches.clear();
            std::mem::take(&mut state.subscribers)
        };
        self.inner.stop_discovery();
        for subscriber in subscribers.into_values() {
            subscriber.finish();
        }
    }

    /// A phone found alive on the network (`address`) or lost (`None`); the discovery's one way in
    /// (tests drive it directly).
    pub fn set_network_presence(&self, udid: &str, address: Option<String>) {
        self.inner.set_network_presence(udid, address);
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        locked(&self.state)
    }

    fn set_network_presence(&self, udid: &str, address: Option<String>) {
        self.state().publish(|registry| registry.set_network(udid, address));
    }

    fn ensure_listening(self: &Arc<Self>) {
        {
            let mut state = self.state();
            if state.listener.is_none() {
                state.listener = Some(OwnedTask::spawn(listen_loop(Arc::downgrade(self))));
            }
        }
        self.start_discovery();
    }

    fn start_discovery(self: &Arc<Self>) {
        let Some(discovery) = self.discovery.clone() else { return };
        if !self.local_network.is_granted() {
            self.watch_for_local_network_intent();
            return;
        }
        let mut state = self.state();
        if state.discovery_started {
            return;
        }
        state.discovery_started = true;
        let previous = state.discovery_operations.take();
        let weak = Arc::downgrade(self);
        state.discovery_operations = Some(tokio::spawn(async move {
            after(previous).await;
            let presence = weak.clone();
            // The catalog re-derives its explanation (and the Doctor its local_network check).
            let deferred = signal_handler(weak.clone());
            let access = signal_handler(weak);
            discovery
                .start(
                    Arc::new(move |udid, address| {
                        if let Some(inner) = presence.upgrade() {
                            inner.set_network_presence(udid, address);
                        }
                    }),
                    Some(deferred),
                    Some(access),
                )
                .await;
        }));
    }

    /// No Bonjour browse (so no Local Network prompt) until the user asked for Wi-Fi: waits for the
    /// gesture, then starts the discovery and offers it the phones usbmuxd already lists.
    fn watch_for_local_network_intent(self: &Arc<Self>) {
        let mut state = self.state();
        if state.intent_watch.is_some() {
            return;
        }
        let (weak, local_network) = (Arc::downgrade(self), self.local_network.clone());
        state.intent_watch = Some(OwnedTask::spawn(async move {
            local_network.wait_until_granted().await;
            let Some(inner) = weak.upgrade() else { return };
            // Nothing below awaits, so dropping this task's own handle does not cut it short.
            let known: Vec<String> = {
                let mut state = inner.state();
                state.intent_watch = None;
                if state.is_synced {
                    state.registry.devices().into_iter().map(|device| device.udid).collect()
                } else {
                    Vec::new()
                }
            };
            LOG.debug("Local Network intent granted; the Wi-Fi discovery starts", &[]);
            inner.start_discovery();
            inner.offer_candidates(known);
        }));
    }

    fn stop_discovery(&self) {
        let Some(discovery) = self.discovery.clone() else { return };
        let mut state = self.state();
        if !state.discovery_started {
            return;
        }
        state.discovery_started = false;
        let previous = state.discovery_operations.take();
        state.discovery_operations = Some(tokio::spawn(async move {
            after(previous).await;
            discovery.stop().await;
        }));
    }

    /// The phones usbmuxd lists, over any transport, may be on the network: the discovery looks for
    /// them.
    fn offer_devices(self: &Arc<Self>, devices: &[UsbMuxdDevice]) {
        let udids: BTreeSet<String> = devices.iter().map(|device| device.udid.clone()).collect();
        self.offer_candidates(udids.into_iter().collect());
    }

    fn offer_candidates(self: &Arc<Self>, udids: Vec<String>) {
        let Some(discovery) = self.discovery.clone() else { return };
        if udids.is_empty() || !self.local_network.is_granted() {
            return;
        }
        self.start_discovery();
        let mut state = self.state();
        let previous = state.discovery_operations.take();
        state.discovery_operations = Some(tokio::spawn(async move {
            after(previous).await;
            discovery.add_candidates(udids).await;
        }));
    }

    /// Replaces USB entries from a `ListDevices` snapshot while preserving the re-enumeration grace
    /// of any device inside an expected CMIO USB mode switch.
    fn apply_snapshot(self: &Arc<Self>, snapshot: &[UsbMuxdDevice]) {
        let now = Instant::now();
        let incoming: HashSet<&str> = snapshot
            .iter()
            .filter(|device| device.transport == DeviceTransport::Usb)
            .map(|device| device.udid.as_str())
            .collect();
        let graced = {
            let mut state = self.state();
            let before = state.registry.devices();
            for udid in &incoming {
                state.deferred_usb_detaches.remove(*udid);
            }
            let mut graced = Vec::new();
            for device in before.iter().filter(|device| device.transports.contains(&DeviceTransport::Usb)) {
                let udid = device.udid.as_str();
                if incoming.contains(udid)
                    || state.expected_usb_reenumeration_until.get(udid).is_none_or(|deadline| now >= *deadline)
                {
                    continue;
                }
                state.registry.begin_usb_reenumeration(udid);
                if !state.deferred_usb_detaches.contains_key(udid) {
                    graced.push(udid.to_owned());
                }
            }
            state.registry.replace_all(snapshot);
            if state.registry.devices() != before {
                state.signal();
            }
            graced
        };
        for udid in graced {
            self.schedule_reenumeration_expiry(udid);
        }
    }

    /// Applies a usbmuxd event, absorbing a brief USB detach when the device is inside an expected
    /// CMIO USB reconfiguration window.
    fn apply_event(self: &Arc<Self>, event: &UsbMuxdEvent) {
        match event {
            UsbMuxdEvent::Attached(device) if device.transport == DeviceTransport::Usb => {
                let mut state = self.state();
                state.deferred_usb_detaches.remove(&device.udid);
                state.publish(|registry| registry.apply(event));
            }
            UsbMuxdEvent::Detached { mux_id } => {
                let now = Instant::now();
                let graced = {
                    let mut state = self.state();
                    let udid = state.registry.usb_udid(*mux_id).map(str::to_owned);
                    let graced = udid.filter(|udid| state.expects_reenumeration(udid, now));
                    state.publish(|registry| {
                        if let Some(udid) = &graced {
                            registry.begin_usb_reenumeration(udid);
                        }
                        registry.apply(event);
                    });
                    graced
                };
                if let Some(udid) = graced {
                    self.schedule_reenumeration_expiry(udid);
                }
            }
            _ => self.state().publish(|registry| registry.apply(event)),
        }
    }

    fn schedule_reenumeration_expiry(self: &Arc<Self>, udid: String) {
        let grace = self.usb_reenumeration_grace;
        let weak = Arc::downgrade(self);
        let expiring = udid.clone();
        let mut state = self.state();
        let task = OwnedTask::spawn(async move {
            tokio::time::sleep(grace).await;
            let Some(inner) = weak.upgrade() else { return };
            let mut state = inner.state();
            // Its own handle: nothing below awaits.
            state.deferred_usb_detaches.remove(&expiring);
            state.publish(|registry| registry.end_usb_reenumeration(&expiring));
        });
        state.deferred_usb_detaches.insert(udid, task);
    }

    /// One `Listen` connection, until usbmuxd goes away.
    async fn listen(weak: &Weak<Self>, client: &UsbMuxdClient) -> TrailResult<ListenEnd> {
        // Listen first, snapshot second: events that arrive meanwhile stay buffered in the stream
        // and are applied after the snapshot, so nothing between the two is lost (a detach of an id
        // the snapshot lacks is ignored; a replayed attach is idempotent).
        let mut events = match client.open_events().await {
            Ok(events) => events,
            Err(_) if client.is_off_without_devices().await => {
                if let Some(inner) = weak.upgrade() {
                    inner.apply_snapshot(&[]);
                    inner.state().is_synced = true;
                }
                return Ok(ListenEnd::OffWithoutDevices);
            }
            // It may have started since. A device is only listed with a connection that hears it leave.
            Err(_) => client.open_events().await?,
        };
        let snapshot = client.list_devices().await?;
        let Some(inner) = weak.upgrade() else { return Ok(ListenEnd::Lost) };
        inner.apply_snapshot(&snapshot);
        inner.state().is_synced = true;
        inner.offer_devices(&snapshot);
        drop(inner);
        while let Some(event) = events.next().await? {
            let Some(inner) = weak.upgrade() else { break };
            inner.apply_event(&event);
            if let UsbMuxdEvent::Attached(device) = &event {
                inner.offer_devices(std::slice::from_ref(device));
            }
        }
        Ok(ListenEnd::Lost)
    }
}

/// Why a `Listen` connection is no more.
enum ListenEnd {
    Lost,
    /// There was none: usbmuxd was off for lack of a device.
    OffWithoutDevices,
}

async fn listen_loop(weak: Weak<Inner>) {
    while let Some(inner) = weak.upgrade() {
        let (client, delay) = (inner.client.clone(), inner.reconnect_delay);
        drop(inner);
        let was_off = match Inner::listen(&weak, &client).await {
            Ok(ListenEnd::OffWithoutDevices) => {
                LOG.debug("usbmuxd is off until a device is connected", &[]);
                true
            }
            Ok(ListenEnd::Lost) => {
                LOG.debug("usbmuxd Listen stream ended; reconnecting", &[]);
                false
            }
            Err(error) => {
                LOG.debug("usbmuxd listener lost; reconnecting", &[("error", LogValue::error(&error))]);
                false
            }
        };
        // usbmuxd is gone: nothing is known to be attached until it is back.
        if let Some(inner) = weak.upgrade() {
            inner.state().publish(IosDeviceRegistry::clear);
        }
        if was_off {
            client.wait_until_started(delay).await;
        } else {
            client.wait_until_back(delay).await;
        }
    }
}

async fn after(previous: Option<JoinHandle<()>>) {
    if let Some(previous) = previous
        && let Err(error) = previous.await
    {
        LOG.debug("discovery operation ended early", &[("error", LogValue::error(&error))]);
    }
}

fn signal_handler(weak: Weak<Inner>) -> Arc<dyn Fn() + Send + Sync> {
    Arc::new(move || {
        if let Some(inner) = weak.upgrade() {
            inner.state().signal();
        }
    })
}
