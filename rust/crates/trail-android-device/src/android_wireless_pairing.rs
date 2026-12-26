//! Pairing and connecting physical Android devices over Wi‑Fi, through the adb server's own
//! socket (`host:pair:`, `host:connect:`, `host:mdns:services`): no `adb` process, and the pairing
//! secret travels on a local socket, never in `argv`.
//!
//! Three things live here, all host-level (no Session):
//! - **Use over Wi‑Fi** for a device already on a cable: turn wireless debugging on over the cable
//!   (`settings put global adb_wifi_enabled 1`); the device announces `_adb-tls-connect` and the
//!   adb server's own mDNS auto-connect connects it. Trail waits for the device's `network` route
//!   in the presence, which is pushed.
//! - **Pairing without a cable**: one attempt per request, a small state machine (QR scanned or
//!   code typed → pair → wait for the route). The secret exists only in the running task: never in
//!   the attempts the topic shows, never in a log line, never in an error.
//! - **Reconnect**: the adb server's mDNS auto-connect, plus one `host:connect` to the last
//!   `IP:port` of a device whose wireless route disappeared. Nothing scans the network.
//!
//! Waiting for the phone to read the QR (or to open its pairing screen) reads `host:mdns:services`
//! on a short interval for as long as the attempt waits and no longer: the adb server has no mDNS
//! push service, and this wait is an operation's own deadline, not an observation.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;
use trail_base::this_host;

use time::OffsetDateTime;
use trail_android::adb::{
    AdbConnectOutcome, AdbConnectionState, AdbDisconnectOutcome, AdbHostAddress, AdbMdnsService, AdbPairOutcome,
    AdbPairingControlling, AdbPairingSecret, AdbServerError, DEFAULT_TIMEOUT, mdns_serial_number,
};
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, DeviceNamespace, DevicePlatform, EventSender, EventStream, OnDrop,
    OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, event_stream, monotonic_deadline,
};
use trail_device::{
    DeviceTransport, DiagnosticField, LocalNetworkIntent, PhysicalDevicePairing, PhysicalDevicePairingDiagnostic,
    PhysicalDevicePairingMethod, PhysicalDevicePairingRequest, PhysicalDevicePairingState, PhysicalDevicePairingTicket,
    SafeDiagnostic, WirelessOnPlugPolicy,
};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    AndroidDeviceShellRunning, AndroidPhysicalDevicePresence, AndroidPhysicalPresenceSnapshot,
    AndroidWirelessServiceBrowsing, default_adb_service_browser,
};

static LOG: Logger = Logger::new(Area::Android, "device.wireless");

/// Whether the adb server can reach the local network, as far as Trail has seen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndroidLocalNetworkEvidence {
    /// A network route is alive in the presence.
    Reachable,
    /// adb refused a connect or pair with `No route to host`, at this time.
    Denied(OffsetDateTime),
    /// Nothing seen either way.
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidWirelessTiming {
    /// How long a QR, or a code without an address, waits for the device's pairing service.
    pub scan_nanoseconds: u64,
    /// How long `pair` has once the service is known.
    pub pair_nanoseconds: u64,
    /// How long after pairing or `connect` the device's wireless route may take to appear.
    pub route_nanoseconds: u64,
    /// How long "Use over Wi‑Fi" waits for the route after turning wireless debugging on.
    pub wireless_route_nanoseconds: u64,
    /// Between turning wireless debugging off and on again, for a device that had it on.
    pub toggle_nanoseconds: u64,
    /// How long a finished attempt stays listed.
    pub terminal_retention_nanoseconds: u64,
    /// The `host:mdns:services` interval while an attempt waits for a pairing service.
    pub mdns_poll_nanoseconds: u64,
    /// How long a phone must stay announced to the daemon's own browse, with no network route and
    /// absent from adb's mDNS, before that counts as adb lacking Local Network access.
    pub mismatch_grace_nanoseconds: u64,
    /// How long a phone seen on the cable without a Wi‑Fi route waits before Trail turns its Wi‑Fi
    /// on: the presence may list the USB route before it identifies the network one, and switching
    /// a phone already on Wi‑Fi would drop that route.
    pub auto_wireless_settle_nanoseconds: u64,
}

impl AndroidWirelessTiming {
    pub const STANDARD: Self = Self {
        scan_nanoseconds: 120_000_000_000,
        pair_nanoseconds: 30_000_000_000,
        route_nanoseconds: 10_000_000_000,
        wireless_route_nanoseconds: 15_000_000_000,
        toggle_nanoseconds: 1_000_000_000,
        terminal_retention_nanoseconds: 60_000_000_000,
        mdns_poll_nanoseconds: 500_000_000,
        mismatch_grace_nanoseconds: 5_000_000_000,
        auto_wireless_settle_nanoseconds: 2_000_000_000,
    };
}

/// What a QR shows: the instance name the phone will publish and the password.
pub type AndroidQRCredentials = (String, String);

/// Where the pairing gets its outside world.
pub struct AndroidWirelessPairingDependencies {
    pub adb: Arc<dyn AdbPairingControlling>,
    pub presence: Arc<AndroidPhysicalDevicePresence>,
    pub shell: Arc<dyn AndroidDeviceShellRunning>,
    pub timing: AndroidWirelessTiming,
    pub clock: SharedClock,
    pub now: Arc<dyn Fn() -> OffsetDateTime + Send + Sync>,
    pub new_id: Arc<dyn Fn() -> String + Send + Sync>,
    pub new_qr_credentials: Arc<dyn Fn() -> TrailResult<AndroidQRCredentials> + Send + Sync>,
    pub service_browser: Arc<dyn AndroidWirelessServiceBrowsing>,
    /// Off by default (daemon setting `turnOnWirelessWhenPlugged`); shared with the iOS adapter.
    pub wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    /// The Bonjour browse asks for Local Network: it starts only after the user's Wi-Fi gesture.
    pub local_network: Arc<LocalNetworkIntent>,
}

impl AndroidWirelessPairingDependencies {
    /// The real clock, ids, credentials and browser, with the setting off and no gesture yet.
    pub fn new(
        adb: Arc<dyn AdbPairingControlling>,
        presence: Arc<AndroidPhysicalDevicePresence>,
        shell: Arc<dyn AndroidDeviceShellRunning>,
    ) -> Self {
        Self {
            adb,
            presence,
            shell,
            timing: AndroidWirelessTiming::STANDARD,
            clock: ContinuousRuntimeClock::shared(),
            now: Arc::new(OffsetDateTime::now_utc),
            new_id: Arc::new(|| uuid::Uuid::new_v4().hyphenated().to_string()),
            new_qr_credentials: Arc::new(AndroidWirelessPairing::random_qr_credentials),
            service_browser: default_adb_service_browser(),
            wireless_on_plug: Arc::default(),
            local_network: Arc::default(),
        }
    }
}

struct Attempt {
    pairing: PhysicalDevicePairing,
    /// Present only while the state is `waitingForScan`.
    qr_payload: Option<String>,
    /// The instance name the device will publish after reading the QR; public by itself (the
    /// password is the secret), kept to tell this attempt's service from another's.
    qr_name: Option<String>,
    task: Option<OwnedTask<()>>,
}

enum Plan {
    Qr { name: String, secret: AdbPairingSecret },
    Code { secret: AdbPairingSecret, address: Option<AdbHostAddress> },
}

/// An attempt's end, other than success: the state it lands in and what to tell the user.
struct Failure {
    state: PhysicalDevicePairingState,
    diagnostic: SafeDiagnostic,
}

impl Failure {
    fn failed(diagnostic: PhysicalDevicePairingDiagnostic, message: &str, fields: Vec<DiagnosticField>) -> Self {
        Self { state: PhysicalDevicePairingState::Failed, diagnostic: diagnostic.diagnostic(message, fields) }
    }
}

enum ServiceWait<'a> {
    Qr(&'a str),
    AnyDevice,
}

#[derive(Default)]
struct State {
    attempts: HashMap<String, Attempt>,
    subscribers: Vec<EventSender<()>>,
    stopped: bool,
    /// The last `IP:port` each device was connected at, from the route the presence showed.
    known_addresses: HashMap<String, AdbHostAddress>,
    previously_networked: HashSet<String>,
    /// The USB plugs (serial + adb transport id, new on every plug) whose Wi‑Fi was already turned
    /// on: once per plug, never once per presence update.
    auto_wireless_plugs: HashSet<String>,
    /// The last presence seen, to apply the setting to the phones already on the cable when it
    /// turns on.
    last_snapshot: Option<AndroidPhysicalPresenceSnapshot>,
    policy_watch: Option<OwnedTask<()>>,
    ownership_watch: Option<OwnedTask<()>>,
    reconnects: HashMap<String, OwnedTask<()>>,
    watch: Option<OwnedTask<()>>,
    /// When adb last answered `No route to host` to a connect or pair Trail asked for; cleared when
    /// a network route is seen alive. The Doctor's `adb_local_network` reads it: no network probe.
    local_network_denied_at: Option<OffsetDateTime>,
    /// Evidence from the daemon's own browse: phones it sees announced that adb's mDNS does not
    /// show and that have no network route. Distinct from `local_network_denied_at` (an explicit
    /// refusal) so that the announcement going away clears only it.
    mismatch_denied_at: Option<OffsetDateTime>,
    mismatch_serials: HashSet<String>,
    announced_serials: HashSet<String>,
    mismatch_checks: HashMap<String, OwnedTask<()>>,
    /// Serials whose Wi‑Fi Trail is turning on right now (by hand or automatic), with how many
    /// calls are at it. Toggling wireless debugging announces the phone before adb connects to it,
    /// so the mismatch check waits: `use_wireless` diagnoses its own outcome, and a phone still
    /// announced without a route once it ends is checked again.
    wireless_switches: HashMap<String, usize>,
    browse_watch: Option<OwnedTask<()>>,
}

impl State {
    fn notify(&mut self) {
        self.subscribers.retain(|subscriber| {
            subscriber.send(());
            !subscriber.is_terminated()
        });
    }

    fn set_local_network_denied(&mut self, at: Option<OffsetDateTime>) {
        let changed = self.local_network_denied_at.is_none() != at.is_none();
        self.local_network_denied_at = at;
        if changed {
            self.notify();
        }
    }

    fn set_mismatch_denied(&mut self, at: Option<OffsetDateTime>) {
        let changed = self.mismatch_denied_at.is_none() != at.is_none();
        self.mismatch_denied_at = at;
        if changed {
            self.notify();
        }
    }
}

struct Inner {
    dependencies: AndroidWirelessPairingDependencies,
    state: Mutex<State>,
}

pub struct AndroidWirelessPairing {
    inner: Arc<Inner>,
}

impl AndroidWirelessPairing {
    /// Attempts that may be waiting at once; a client that loops cannot pile up polling tasks.
    pub(crate) const MAXIMUM_ACTIVE_ATTEMPTS: usize = 8;

    #[cfg(target_os = "macos")]
    pub(crate) const LOCAL_NETWORK_MESSAGE: &'static str = "macOS refused the connection (No route to host): the running adb server has no Local Network access, \
         because another program started it without that permission or because the app that started it quit \
         (relaunched or updated). Allow Local Network for Trail in System Settings, then run \
         `adb kill-server` and Trail starts it again (Trail never stops it itself; other tools use it too). \
         It also happens when the phone is not on this network.";
    #[cfg(not(target_os = "macos"))]
    pub(crate) const LOCAL_NETWORK_MESSAGE: &'static str = "The adb server does not reach the phone over the network: another program may have started it without \
         network discovery, or the phone is not on this network. Check the network, then run `adb kill-server` \
         and Trail starts it again (Trail never stops it itself; other tools use it too).";

    #[cfg(target_os = "macos")]
    const ROUTE_TIMEOUT_MESSAGE: &'static str = "Wireless debugging is on, but the device did not show up over Wi‑Fi. \
         The phone and this Mac must be on the same network, and Trail needs Local Network access.";
    #[cfg(not(target_os = "macos"))]
    const ROUTE_TIMEOUT_MESSAGE: &'static str = "Wireless debugging is on, but the device did not show up over Wi‑Fi. \
         The phone and this computer must be on the same network.";

    pub fn new(dependencies: AndroidWirelessPairingDependencies) -> Self {
        Self { inner: Arc::new(Inner { dependencies, state: Mutex::default() }) }
    }

    /// The adb server, for the Doctor's `adb_mdns` check as well.
    pub fn adb(&self) -> &Arc<dyn AdbPairingControlling> {
        &self.inner.dependencies.adb
    }

    /// `trail-<8 hex>` and 12 hex digits from the system's secure generator.
    pub fn random_qr_credentials() -> TrailResult<AndroidQRCredentials> {
        let mut bytes = [0u8; 10];
        getrandom::fill(&mut bytes)
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The pairing credentials are not valid."))?;
        let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
        Ok((format!("trail-{}", &hex[..8]), hex[8..].to_owned()))
    }

    /// The text a phone's "Pair device with QR code" camera reads.
    pub(crate) fn qr_payload(name: &str, password: &str) -> String {
        format!("WIFI:T:ADB;S:{name};P:{password};;")
    }

    // Pairing attempts

    /// Starts one attempt and returns at once. Must run inside the async runtime.
    pub fn start(&self, request: &PhysicalDevicePairingRequest) -> TrailResult<PhysicalDevicePairingTicket> {
        let dependencies = &self.inner.dependencies;
        let mut state = self.inner.state();
        if state.stopped {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "The adapter is shutting down."));
        }
        if request.platform != DevicePlatform::Android {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "This adapter pairs Android devices only.")
                .detail("field", "platform"));
        }
        let active = state.attempts.values().filter(|attempt| !attempt.pairing.state.is_terminal()).count();
        if active >= Self::MAXIMUM_ACTIVE_ATTEMPTS {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "Too many pairing attempts are running; cancel one first.",
            )
            .retryable(true));
        }
        let address = match &request.address {
            Some(text) => Some(AdbHostAddress::parse(text).ok_or_else(invalid_address)?),
            None => None,
        };

        let id = (dependencies.new_id)();
        let started_at = (dependencies.now)();
        let has_address = address.is_some();
        let mut qr_payload = None;
        let mut qr_name = None;
        let (plan, pairing_state) = match request.method {
            PhysicalDevicePairingMethod::Qr => {
                let (name, password) = (dependencies.new_qr_credentials)()?;
                let secret = AdbPairingSecret::new(&password).ok_or_else(|| {
                    TrailError::new(TrailErrorCode::Internal, "The pairing credentials are not valid.")
                })?;
                qr_payload = Some(Self::qr_payload(&name, &password));
                qr_name = Some(name.clone());
                (Plan::Qr { name, secret }, PhysicalDevicePairingState::WaitingForScan)
            }
            PhysicalDevicePairingMethod::Code => {
                let secret =
                    request.code.as_ref().and_then(|code| code.with_value(AdbPairingSecret::new)).ok_or_else(|| {
                        TrailError::new(TrailErrorCode::InvalidArgument, "A pairing code is letters and digits only.")
                            .detail("field", "code")
                    })?;
                let pairing_state = if has_address {
                    PhysicalDevicePairingState::Pairing
                } else {
                    PhysicalDevicePairingState::Discovering
                };
                (Plan::Code { secret, address }, pairing_state)
            }
        };
        let wait_nanoseconds = if pairing_state == PhysicalDevicePairingState::Pairing {
            dependencies.timing.pair_nanoseconds
        } else {
            dependencies.timing.scan_nanoseconds
        };
        let pairing = PhysicalDevicePairing {
            id: id.clone(),
            platform: DevicePlatform::Android,
            method: request.method,
            state: pairing_state,
            device_id: None,
            diagnostic: None,
            started_at,
            expires_at: started_at + Duration::from_nanos(wait_nanoseconds),
        };
        let task = OwnedTask::spawn(run(Arc::clone(&self.inner), id.clone(), plan));
        state.attempts.insert(
            id.clone(),
            Attempt { pairing: pairing.clone(), qr_payload: qr_payload.clone(), qr_name, task: Some(task) },
        );
        LOG.debug(
            "wireless pairing started",
            &[
                ("method", LogValue::public(request.method.as_str())),
                ("pairing", LogValue::id(&id)),
                ("has_address", LogValue::public(has_address)),
            ],
        );
        state.notify();
        Ok(PhysicalDevicePairingTicket::new(pairing, qr_payload))
    }

    pub fn cancel(&self, id: &str) -> TrailResult<PhysicalDevicePairing> {
        let task = {
            let mut state = self.inner.state();
            let Some(attempt) = state.attempts.get_mut(id) else {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "There is no such pairing attempt; it may have ended a while ago.",
                )
                .detail("field", "id"));
            };
            if attempt.pairing.state.is_terminal() { None } else { attempt.task.take() }
        };
        drop(task);
        self.inner.cancelled(id);
        self.inner.state().attempts.get(id).map(|attempt| attempt.pairing.clone()).ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "The pairing attempt left the list while being cancelled.")
        })
    }

    pub fn ticket(&self, id: &str) -> Option<PhysicalDevicePairingTicket> {
        self.inner
            .state()
            .attempts
            .get(id)
            .map(|attempt| PhysicalDevicePairingTicket::new(attempt.pairing.clone(), attempt.qr_payload.clone()))
    }

    pub fn pairings(&self) -> Vec<PhysicalDevicePairing> {
        let mut pairings: Vec<_> =
            self.inner.state().attempts.values().map(|attempt| attempt.pairing.clone()).collect();
        pairings.sort_by(|a, b| (a.started_at, &a.id).cmp(&(b.started_at, &b.id)));
        pairings
    }

    /// A signal now (so a reader subscribes before it reads) and after every change.
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        sender.send(());
        self.inner.state().subscribers.push(sender);
        stream
    }

    // Connect, disconnect

    /// `host:connect` to the address the device's wireless debugging screen shows. Returns the
    /// device once its route shows up in the presence, `None` when it connected but has not
    /// identified itself within the route wait.
    pub async fn connect(&self, text: &str) -> TrailResult<Option<DeviceId>> {
        let inner = &self.inner;
        let address = AdbHostAddress::parse(text).ok_or_else(invalid_address)?;
        inner.dependencies.presence.start();
        let outcome = match inner.dependencies.adb.connect(&address).await {
            Ok(outcome) => outcome,
            Err(error) => {
                LOG.debug("wireless connect failed", &address_error(&address.to_string(), &error));
                return Err(connect_error(&error));
            }
        };
        match &outcome {
            AdbConnectOutcome::Connected { .. } => {
                let adb_serial = address.to_string();
                Ok(inner
                    .await_route(inner.dependencies.timing.route_nanoseconds, |snapshot| {
                        snapshot
                            .devices
                            .iter()
                            .find(|device| {
                                device.routes.iter().any(|route| {
                                    route.adb_serial == adb_serial && route.state == AdbConnectionState::Device
                                })
                            })
                            .map(|device| device.device_id.clone())
                    })
                    .await)
            }
            AdbConnectOutcome::Failed { reason } => {
                LOG.debug(
                    "wireless connect refused",
                    &[("address", LogValue::private(&address)), ("reason", LogValue::private(reason))],
                );
                inner.record_local_network_denial(&outcome);
                Err(refusal_error(&outcome))
            }
        }
    }

    /// Removes the wireless route; the device stays paired. A route that is not there is not an
    /// error.
    pub async fn disconnect(&self, text: &str) -> TrailResult<()> {
        let address = AdbHostAddress::parse(text).ok_or_else(invalid_address)?;
        // The user asked for this route to go: the reconnect watch must not bring it back.
        self.inner.state().known_addresses.retain(|_, known| *known != address);
        match self.inner.dependencies.adb.disconnect(&address).await {
            Ok(outcome) => {
                log_not_connected(&address.to_string(), &outcome);
                Ok(())
            }
            Err(error) => {
                LOG.debug("wireless disconnect failed", &address_error(&address.to_string(), &error));
                Err(connect_error(&error))
            }
        }
    }

    /// Removes every wireless route of the device (the adb server's mDNS routes included); the
    /// device stays paired and the reconnect watch does not bring the route back. A device without
    /// a wireless route is not an error, and a route that outlives the disconnect is only logged.
    pub async fn disconnect_wireless(&self, device_id: &DeviceId) -> TrailResult<()> {
        let inner = &self.inner;
        inner.dependencies.presence.start();
        let snapshot = inner.dependencies.presence.current();
        let observation = snapshot
            .devices
            .iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| device_not_found(device_id))?;
        let serial_number = observation.serial_number.clone();
        // The user asked for the routes to go: the reconnect watch must not bring them back.
        inner.state().known_addresses.remove(&serial_number);
        let network_routes: Vec<_> =
            observation.routes.iter().filter(|route| route.transport == DeviceTransport::Network).collect();
        if network_routes.is_empty() {
            LOG.debug(
                "wireless disconnect: the device has no wireless route",
                &[("device", LogValue::id(device_id.as_str()))],
            );
            return Ok(());
        }
        for route in network_routes {
            // The route's own adb serial: `ip:port` for a manual connect, the mDNS service name for
            // adb's auto-connect. adb names an auto-connected transport by the service, so its
            // `ip:port` answers `no such device` (moto g54, adb 37.0.1).
            let target = route.adb_serial.as_str();
            match inner.dependencies.adb.disconnect_target(target).await {
                Ok(outcome) => log_not_connected(target, &outcome),
                Err(error) => {
                    LOG.debug("wireless disconnect failed", &address_error(target, &error));
                    return Err(connect_error(&error));
                }
            }
        }
        // The presence is pushed: wait for the device to lose its network route.
        let gone = inner
            .await_route(inner.dependencies.timing.route_nanoseconds, |snapshot| {
                network_route(&serial_number, snapshot).is_none().then(|| device_id.clone())
            })
            .await;
        if gone.is_none() {
            LOG.debug("wireless route still present after disconnect", &[("device", LogValue::id(device_id.as_str()))]);
        }
        Ok(())
    }

    // Use over Wi‑Fi

    /// Turns wireless debugging on through the cable the device is on and waits for its `network`
    /// route. A device that already has one returns at once. The setting stays on afterwards: the
    /// user asked for the device over Wi‑Fi.
    pub async fn use_wireless(&self, device_id: &DeviceId) -> TrailResult<()> {
        Inner::use_wireless(&self.inner, device_id).await
    }

    // Reconnect

    /// Watches the presence (which starts it): a device whose wireless route was at an `IP:port`
    /// and disappears gets one `host:connect` to that address. A device found through mDNS is left
    /// to the adb server's own auto-connect. Idempotent.
    pub fn start_reconnect_watch(&self) {
        let mut state = self.inner.state();
        if state.watch.is_some() || state.stopped {
            return;
        }
        let presence = Arc::clone(&self.inner.dependencies.presence);
        let weak = Arc::downgrade(&self.inner);
        state.watch = Some(OwnedTask::spawn(async move {
            presence.start();
            let mut updates = presence.updates();
            while let Some(snapshot) = updates.next().await {
                let Some(inner) = weak.upgrade() else { return };
                Inner::observe(&inner, snapshot);
            }
        }));
        state.browse_watch = Some(OwnedTask::spawn(browse(Arc::downgrade(&self.inner))));
        state.policy_watch = Some(OwnedTask::spawn(watch_policy(Arc::downgrade(&self.inner))));
        state.ownership_watch = Some(OwnedTask::spawn(watch_ownership(Arc::downgrade(&self.inner))));
    }

    /// After Trail restarted the adb server: the old server's denial says nothing about the new one.
    /// Phones still announced are checked again after the grace, so a server that still cannot see
    /// them is denied again.
    pub fn reset_local_network_evidence(&self) {
        let mut state = self.inner.state();
        state.set_local_network_denied(None);
        state.mismatch_checks.clear();
        state.mismatch_serials.clear();
        state.set_mismatch_denied(None);
        for serial in state.announced_serials.clone() {
            Inner::schedule_mismatch_check(&self.inner, &mut state, &serial);
        }
    }

    /// What the Doctor knows about the adb server's Local Network access, from evidence alone: a
    /// live network route proves it works; the last `No route to host` says it does not; nothing
    /// otherwise.
    pub fn local_network_evidence(&self) -> AndroidLocalNetworkEvidence {
        self.inner.local_network_evidence()
    }

    /// Ends every attempt and the reconnect watch. Nothing starts after it.
    pub fn shutdown(&self) {
        let running: Vec<String> = {
            let mut state = self.inner.state();
            state.stopped = true;
            state.watch = None;
            state.browse_watch = None;
            state.policy_watch = None;
            state.ownership_watch = None;
            state.mismatch_checks.clear();
            state.reconnects.clear();
            state
                .attempts
                .iter_mut()
                .filter_map(|(id, attempt)| {
                    attempt.task = None;
                    (!attempt.pairing.state.is_terminal()).then(|| id.clone())
                })
                .collect()
        };
        for id in running {
            self.inner.cancelled(&id);
        }
        for subscriber in std::mem::take(&mut self.inner.state().subscribers) {
            subscriber.finish();
        }
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn sleep(&self, nanoseconds: u64) {
        self.dependencies.clock.sleep_for(Duration::from_nanos(nanoseconds)).await;
    }

    fn cancelled(self: &Arc<Self>, id: &str) {
        self.transition(
            id,
            PhysicalDevicePairingState::Cancelled,
            None,
            Some(
                PhysicalDevicePairingDiagnostic::PairingCancelled.diagnostic("The pairing was cancelled.", Vec::new()),
            ),
        );
    }

    fn transition(
        self: &Arc<Self>,
        id: &str,
        to: PhysicalDevicePairingState,
        device_id: Option<DeviceId>,
        diagnostic: Option<SafeDiagnostic>,
    ) {
        let mut state = self.state();
        let Some(attempt) = state.attempts.get_mut(id) else { return };
        if attempt.pairing.state.is_terminal() {
            return;
        }
        let mut fields = vec![("pairing", LogValue::id(id)), ("state", LogValue::public(to.as_str()))];
        if let Some(diagnostic) = &diagnostic {
            fields.push(("diagnostic", LogValue::id(&diagnostic.code)));
        }
        attempt.pairing.state = to;
        if device_id.is_some() {
            attempt.pairing.device_id = device_id;
        }
        attempt.pairing.diagnostic = diagnostic;
        if to != PhysicalDevicePairingState::WaitingForScan {
            attempt.qr_payload = None;
        }
        LOG.debug("wireless pairing state", &fields);
        if to.is_terminal() {
            self.schedule_removal(id.to_owned());
        }
        state.notify();
    }

    fn schedule_removal(self: &Arc<Self>, id: String) {
        let weak = Arc::downgrade(self);
        let clock = Arc::clone(&self.dependencies.clock);
        let retention = Duration::from_nanos(self.dependencies.timing.terminal_retention_nanoseconds);
        tokio::spawn(async move {
            clock.sleep_for(retention).await;
            let Some(inner) = weak.upgrade() else { return };
            let mut state = inner.state();
            if state.attempts.get(&id).is_some_and(|attempt| attempt.pairing.state.is_terminal()) {
                state.attempts.remove(&id);
                state.notify();
            }
        });
    }

    // One attempt

    async fn execute(self: &Arc<Self>, id: &str, plan: Plan) -> Result<(), Failure> {
        let dependencies = &self.dependencies;
        let (address, secret) = match plan {
            Plan::Qr { name, secret } => {
                self.require_mdns().await?;
                (self.await_pairing_service(ServiceWait::Qr(&name)).await?.address, secret)
            }
            Plan::Code { secret, address: Some(address) } => (address, secret),
            Plan::Code { secret, address: None } => {
                self.require_mdns().await?;
                (self.await_pairing_service(ServiceWait::AnyDevice).await?.address, secret)
            }
        };
        dependencies.presence.start();
        self.transition(id, PhysicalDevicePairingState::Pairing, None, None);
        let named = match self.pair(&address, &secret).await? {
            AdbPairOutcome::Paired { serial_number, .. } => serial_number,
            AdbPairOutcome::Rejected { reason } => {
                let failure = rejection(&reason);
                if failure.diagnostic.code == PhysicalDevicePairingDiagnostic::LocalNetworkDenied.as_str() {
                    let now = (dependencies.now)();
                    self.state().set_local_network_denied(Some(now));
                }
                return Err(failure);
            }
        };
        let identified = named.and_then(|serial| {
            DeviceId::new(DeviceNamespace::AndroidDevice, &serial).ok().map(|device_id| (serial, device_id))
        });
        let Some((serial_number, device_id)) = identified else {
            // Paired, but the answer did not name the device: nothing to wait a route for.
            LOG.debug("wireless pairing answer did not name the device", &[("pairing", LogValue::id(id))]);
            self.transition(id, PhysicalDevicePairingState::PairedNotConnected, None, Some(address_needed()));
            return Ok(());
        };
        self.transition(id, PhysicalDevicePairingState::Paired, Some(device_id.clone()), None);
        self.transition(id, PhysicalDevicePairingState::Connecting, Some(device_id.clone()), None);
        self.connect_paired_device(&serial_number).await;
        let routed = self
            .await_route(dependencies.timing.route_nanoseconds, |snapshot| network_route(&serial_number, snapshot))
            .await;
        match routed {
            Some(routed) => self.transition(id, PhysicalDevicePairingState::Connected, Some(routed), None),
            None => self.transition(
                id,
                PhysicalDevicePairingState::PairedNotConnected,
                Some(device_id),
                Some(address_needed()),
            ),
        }
        Ok(())
    }

    async fn require_mdns(&self) -> Result<(), Failure> {
        let running =
            self.dependencies.adb.is_mdns_running().await.map_err(|error| {
                adb_failure(&error, PhysicalDevicePairingDiagnostic::AdbMdnsUnavailable, "mdns check")
            })?;
        if running {
            return Ok(());
        }
        Err(Failure::failed(
            PhysicalDevicePairingDiagnostic::AdbMdnsUnavailable,
            "The adb server's mDNS is off, so the phone's pairing service cannot be found. \
             Pair with the code and the address the phone shows.",
            Vec::new(),
        ))
    }

    /// Reads `host:mdns:services` on an interval until the awaited pairing service shows up, the
    /// attempt is cancelled or the scan wait passes.
    async fn await_pairing_service(&self, wait: ServiceWait<'_>) -> Result<AdbMdnsService, Failure> {
        let clock = &self.dependencies.clock;
        let deadline = monotonic_deadline(Duration::from_nanos(self.dependencies.timing.scan_nanoseconds), clock.now());
        loop {
            match self.dependencies.adb.mdns_services().await {
                Ok(services) => match wait {
                    ServiceWait::Qr(name) => {
                        if let Some(found) =
                            services.into_iter().find(|service| service.is_pairing() && service.instance == name)
                        {
                            return Ok(found);
                        }
                    }
                    ServiceWait::AnyDevice => {
                        let own: HashSet<String> =
                            self.state().attempts.values().filter_map(|attempt| attempt.qr_name.clone()).collect();
                        let mut candidates: Vec<_> = services
                            .into_iter()
                            .filter(|service| service.is_pairing() && !own.contains(&service.instance))
                            .collect();
                        if candidates.len() > 1 {
                            return Err(Failure::failed(
                                PhysicalDevicePairingDiagnostic::PairingServiceAmbiguous,
                                "More than one device offers pairing. Give the address its pairing screen shows.",
                                vec![DiagnosticField::new("services", candidates.len().to_string())],
                            ));
                        }
                        if let Some(only) = candidates.pop() {
                            return Ok(only);
                        }
                    }
                },
                // A server that went away ends the wait; a slow answer only costs one interval.
                Err(error @ AdbServerError::ServerUnavailable { .. }) => {
                    return Err(adb_failure(
                        &error,
                        PhysicalDevicePairingDiagnostic::AdbServerUnavailable,
                        "mdns services",
                    ));
                }
                Err(error) => {
                    LOG.debug("wireless pairing could not list mDNS services", &[("error", LogValue::error(&error))])
                }
            }
            if clock.now() >= deadline {
                return Err(match wait {
                    ServiceWait::Qr(_) => Failure {
                        state: PhysicalDevicePairingState::Expired,
                        diagnostic: PhysicalDevicePairingDiagnostic::PairingExpired
                            .diagnostic("The QR code was not scanned in time.", Vec::new()),
                    },
                    ServiceWait::AnyDevice => Failure::failed(
                        PhysicalDevicePairingDiagnostic::PairingServiceNotFound,
                        "No device is offering pairing on this network. Open the pairing code screen on the phone, \
                         or give its address.",
                        Vec::new(),
                    ),
                });
            }
            self.sleep(self.dependencies.timing.mdns_poll_nanoseconds).await;
        }
    }

    async fn pair(&self, address: &AdbHostAddress, secret: &AdbPairingSecret) -> Result<AdbPairOutcome, Failure> {
        let started = self.dependencies.clock.now();
        match self.dependencies.adb.pair(address, secret).await {
            Ok(outcome) => {
                let elapsed = self.dependencies.clock.now().saturating_sub(started) / 1_000_000;
                LOG.debug(
                    "wireless pair answered",
                    &[
                        ("address", LogValue::private(address)),
                        ("paired", LogValue::public(matches!(outcome, AdbPairOutcome::Paired { .. }))),
                        ("duration_ms", LogValue::public(elapsed)),
                    ],
                );
                Ok(outcome)
            }
            Err(error) => {
                LOG.debug("wireless pair failed", &address_error(&address.to_string(), &error));
                Err(adb_failure(&error, PhysicalDevicePairingDiagnostic::PairingRejected, "pair"))
            }
        }
    }

    /// A device that announces `_adb-tls-connect` is connected right away instead of waiting for
    /// the server's own auto-connect; failing to is not an error (the route wait decides).
    async fn connect_paired_device(&self, serial_number: &str) {
        let adb = &self.dependencies.adb;
        let outcome = async {
            let Some(service) = announced_connect_service(adb.mdns_services().await?, serial_number) else {
                return Ok(None);
            };
            let outcome = adb.connect(&service.address).await?;
            Ok::<_, AdbServerError>(Some((service.address, outcome)))
        }
        .await;
        match outcome {
            Ok(Some((address, outcome))) => {
                self.record_local_network_denial(&outcome);
                LOG.debug(
                    "wireless connect after pairing",
                    &[("address", LogValue::private(address)), ("outcome", LogValue::public(describe(&outcome)))],
                );
            }
            Ok(None) => {}
            Err(error) => LOG.debug(
                "wireless connect after pairing was not possible",
                &[("device", LogValue::id(serial_number)), ("error", LogValue::error(&error))],
            ),
        }
    }

    /// The first device `matches` picks from a presence update, or `None` after the timeout (or
    /// when the presence stops). The updates start with the current snapshot, so nothing between
    /// the caller's last look and this wait is missed.
    async fn await_route(
        &self,
        timeout_nanoseconds: u64,
        matches: impl Fn(&AndroidPhysicalPresenceSnapshot) -> Option<DeviceId> + Send,
    ) -> Option<DeviceId> {
        let mut updates = self.dependencies.presence.updates();
        let found = async {
            while let Some(snapshot) = updates.next().await {
                if let Some(device_id) = matches(&snapshot) {
                    return Some(device_id);
                }
            }
            None
        };
        tokio::select! {
            biased;
            found = found => found,
            () = self.sleep(timeout_nanoseconds) => None,
        }
    }

    async fn use_wireless(self: &Arc<Self>, device_id: &DeviceId) -> TrailResult<()> {
        let dependencies = &self.dependencies;
        dependencies.presence.start();
        let snapshot = dependencies.presence.current();
        let observation = snapshot
            .devices
            .iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| device_not_found(device_id))?;
        let serial_number = observation.serial_number.clone();
        if network_route(&serial_number, &snapshot).is_some() {
            return Ok(());
        }
        let usb = observation
            .routes
            .iter()
            .find(|route| route.transport == DeviceTransport::Usb && route.state == AdbConnectionState::Device)
            .ok_or_else(|| {
                failure(
                    TrailErrorCode::DeviceNotReady,
                    PhysicalDevicePairingDiagnostic::WirelessNeedsCable,
                    "Use over Wi‑Fi starts from a USB cable: plug the phone in, or pair it with a QR code or a code.",
                )
            })?;

        *self.state().wireless_switches.entry(serial_number.clone()).or_insert(0) += 1;
        let switching = (Arc::clone(self), serial_number.clone());
        let _switching = OnDrop::new(move || Inner::end_wireless_switch(&switching.0, &switching.1));
        self.enable_wireless_debugging(&usb.adb_serial, device_id).await?;

        let route = |snapshot: &AndroidPhysicalPresenceSnapshot| network_route(&serial_number, snapshot);
        if self.await_route(dependencies.timing.wireless_route_nanoseconds, route).await.is_some() {
            return Ok(());
        }

        // adb's auto-connect did not answer in time: if the phone announces itself, connect to it.
        let announced = match dependencies.adb.mdns_services().await {
            Ok(services) => announced_connect_service(services, &serial_number),
            Err(error) => {
                LOG.debug(
                    "wireless mDNS services could not be read",
                    &[("device", LogValue::id(&serial_number)), ("error", LogValue::error(&error))],
                );
                None
            }
        };
        if let Some(service) = announced {
            let outcome = dependencies.adb.connect(&service.address).await.map_err(|error| connect_error(&error))?;
            if matches!(outcome, AdbConnectOutcome::Failed { .. }) {
                self.record_local_network_denial(&outcome);
                return Err(refusal_error(&outcome));
            }
            if self.await_route(dependencies.timing.route_nanoseconds, route).await.is_some() {
                return Ok(());
            }
        }
        // The phone announces itself (the daemon's own browse sees it) but adb's mDNS does not, or
        // adb was already refused: the adb server lacks Local Network access. Say so, not "same
        // network".
        let denied = || {
            failure(
                TrailErrorCode::DeviceNotReady,
                PhysicalDevicePairingDiagnostic::LocalNetworkDenied,
                AndroidWirelessPairing::LOCAL_NETWORK_MESSAGE,
            )
        };
        if matches!(self.local_network_evidence(), AndroidLocalNetworkEvidence::Denied(_)) {
            return Err(denied());
        }
        {
            let mut state = self.state();
            if state.announced_serials.contains(&serial_number) {
                LOG.debug(
                    "wireless route timed out: phone announced to the daemon but invisible to adb",
                    &[("device", LogValue::id(&serial_number)), ("origin", LogValue::public("wirelessSwitch"))],
                );
                state.mismatch_serials.insert(serial_number.clone());
                state.set_mismatch_denied(Some((dependencies.now)()));
                return Err(denied());
            }
        }
        Err(failure(
            TrailErrorCode::DeviceNotReady,
            PhysicalDevicePairingDiagnostic::WirelessRouteTimeout,
            AndroidWirelessPairing::ROUTE_TIMEOUT_MESSAGE,
        )
        .retryable(true))
    }

    fn end_wireless_switch(self: &Arc<Self>, serial: &str) {
        let mut state = self.state();
        let remaining = state.wireless_switches.get(serial).copied().unwrap_or(1).saturating_sub(1);
        if remaining > 0 {
            state.wireless_switches.insert(serial.to_owned(), remaining);
            return;
        }
        state.wireless_switches.remove(serial);
        if state.announced_serials.contains(serial) {
            Self::schedule_mismatch_check(self, &mut state, serial);
        }
    }

    async fn enable_wireless_debugging(&self, adb_serial: &str, device: &DeviceId) -> TrailResult<()> {
        const KEY: &str = "adb_wifi_enabled";
        let get = format!("settings get global {KEY}");
        let current = self.shell_output(adb_serial, &get, device).await?;
        if current == "1" {
            // Already on without a route (its port or network changed): off and on makes adbd
            // announce itself again.
            self.shell_output(adb_serial, &format!("settings put global {KEY} 0"), device).await?;
            self.sleep(self.dependencies.timing.toggle_nanoseconds).await;
        }
        self.shell_output(adb_serial, &format!("settings put global {KEY} 1"), device).await?;
        let after = self.shell_output(adb_serial, &get, device).await?;
        if after != "1" {
            LOG.debug(
                "wireless debugging setting was not taken",
                &[("device", LogValue::id(device.as_str())), ("value", LogValue::private(&after))],
            );
            return Err(failure(
                TrailErrorCode::DeviceNotReady,
                PhysicalDevicePairingDiagnostic::WirelessEnableFailed,
                "The phone did not turn wireless debugging on from the cable. Turn it on in Developer options.",
            ));
        }
        // The setting is left on (see `use_wireless`): Trail changed a device setting that outlives
        // the Session, so the previous value is on record for whoever investigates a phone that
        // keeps wireless debugging on.
        LOG.debug(
            "wireless debugging turned on by Trail through the cable; it stays on",
            &[
                ("device", LogValue::id(device.as_str())),
                ("setting", LogValue::private(KEY)),
                ("previous", LogValue::private(&current)),
            ],
        );
        Ok(())
    }

    async fn shell_output(&self, adb_serial: &str, command: &str, device: &DeviceId) -> TrailResult<String> {
        match self.dependencies.shell.run(adb_serial, command, DEFAULT_TIMEOUT).await {
            Ok(output) => Ok(output.trim().to_owned()),
            Err(error) => {
                LOG.debug(
                    "wireless debugging shell failed",
                    &[("device", LogValue::id(device.as_str())), ("error", LogValue::error(&error))],
                );
                Err(failure(
                    TrailErrorCode::DeviceNotReady,
                    PhysicalDevicePairingDiagnostic::WirelessEnableFailed,
                    concat!(
                        "The phone did not answer over the cable. Check that it is unlocked and still trusts ",
                        this_host!(),
                        "."
                    ),
                ))
            }
        }
    }

    // Presence, setting and ownership

    fn observe(self: &Arc<Self>, snapshot: AndroidPhysicalPresenceSnapshot) {
        // An unreachable server lists no devices; that is not a route lost.
        if !snapshot.server_reachable {
            return;
        }
        let mut state = self.state();
        let mut networked = HashSet::new();
        for device in &snapshot.devices {
            let Some(route) = device
                .routes
                .iter()
                .find(|route| route.transport == DeviceTransport::Network && route.state == AdbConnectionState::Device)
            else {
                continue;
            };
            networked.insert(device.serial_number.clone());
            state.set_local_network_denied(None);
            state.mismatch_serials.remove(&device.serial_number);
            if let Some(address) = AdbHostAddress::parse(&route.adb_serial) {
                state.known_addresses.insert(device.serial_number.clone(), address);
            }
        }
        state.last_snapshot = Some(snapshot.clone());
        if self.dependencies.wireless_on_plug.is_enabled() {
            self.enable_wireless_once(&mut state, &snapshot, &networked);
        }
        let lost: Vec<String> = state.previously_networked.difference(&networked).cloned().collect();
        state.previously_networked = networked;
        if state.mismatch_serials.is_empty() {
            state.set_mismatch_denied(None);
        }
        for serial in &lost {
            // A route that drops while the phone stays announced is checked again (the app that
            // owned adb's Local Network access may have quit).
            if state.announced_serials.contains(serial) {
                Self::schedule_mismatch_check(self, &mut state, serial);
            }
        }
        for serial in lost {
            if state.reconnects.contains_key(&serial) {
                continue;
            }
            let Some(address) = state.known_addresses.get(&serial).cloned() else {
                LOG.debug(
                    "wireless route lost without a known address: left to adb's mDNS auto-connect",
                    &[("device", LogValue::id(&serial))],
                );
                continue;
            };
            let task = OwnedTask::spawn(reconnect(Arc::downgrade(self), serial.clone(), address));
            state.reconnects.insert(serial, task);
        }
    }

    /// Once per USB plug of an authorized phone with no Wi‑Fi route: turns wireless debugging on
    /// through the cable (`use_wireless`), so the phone stays reachable when the cable goes, with no
    /// QR code and no code to type. In the background: presence never waits for it; a failure is
    /// logged and waits for the next plug.
    fn enable_wireless_once(
        self: &Arc<Self>,
        state: &mut State,
        snapshot: &AndroidPhysicalPresenceSnapshot,
        networked: &HashSet<String>,
    ) {
        let mut plugs = HashSet::new();
        for device in &snapshot.devices {
            let Some(usb) = device
                .routes
                .iter()
                .find(|route| route.transport == DeviceTransport::Usb && route.state == AdbConnectionState::Device)
            else {
                continue;
            };
            let plug = format!("{}|{}", device.serial_number, usb.transport_id.as_deref().unwrap_or(&usb.adb_serial));
            plugs.insert(plug.clone());
            // A plug already on Wi-Fi needs nothing and counts as handled whoever uses the device:
            // the user turning wireless debugging off by hand with the cable in is kept.
            if networked.contains(&device.serial_number) {
                state.auto_wireless_plugs.insert(plug);
                continue;
            }
            // A device this daemon does not use is not touched, nor is its plug marked handled: it
            // is applied once when the device comes into use here (`watch_ownership`).
            if !self.dependencies.wireless_on_plug.may_change(&device.device_id) {
                LOG.debug(
                    "Wi-Fi on plug skipped: device not owned",
                    &[("device", LogValue::id(device.device_id.as_str()))],
                );
                continue;
            }
            if !state.auto_wireless_plugs.insert(plug) {
                continue;
            }
            let device_id = device.device_id.clone();
            let weak = Arc::downgrade(self);
            let clock = Arc::clone(&self.dependencies.clock);
            let settle = Duration::from_nanos(self.dependencies.timing.auto_wireless_settle_nanoseconds);
            tokio::spawn(async move {
                clock.sleep_for(settle).await;
                let Some(inner) = weak.upgrade() else { return };
                // Returns at once when the Wi‑Fi route showed up meanwhile.
                match inner.use_wireless(&device_id).await {
                    Ok(()) => LOG.info(
                        "physical device Wi‑Fi turned on through the cable",
                        &[("device", LogValue::id(device_id.as_str()))],
                    ),
                    Err(error) => LOG.debug(
                        "physical device Wi‑Fi could not be turned on through the cable",
                        &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
                    ),
                }
            });
        }
        // Forget unplugged cables: the next plug of the same phone gets a new adb transport id
        // anyway.
        state.auto_wireless_plugs.retain(|plug| plugs.contains(plug));
    }

    /// Turning the setting on applies it once to the phones on the cable now, as if just plugged;
    /// a device that became owned gets its plug applied once (handled plugs stay handled).
    fn apply_to_plugged_phones(self: &Arc<Self>, forget_handled: bool) {
        let mut state = self.state();
        if forget_handled {
            state.auto_wireless_plugs.clear();
        }
        let Some(snapshot) = state.last_snapshot.clone() else {
            LOG.debug("Wi-Fi on plug turned on before any presence was seen; the next plug applies", &[]);
            return;
        };
        let networked = state.previously_networked.clone();
        self.enable_wireless_once(&mut state, &snapshot, &networked);
    }

    // mDNS mismatch (adb server without Local Network)

    fn announcements_changed(self: &Arc<Self>, names: &HashSet<String>) {
        let serials: HashSet<String> = names.iter().filter_map(|name| mdns_serial_number(name)).collect();
        let mut state = self.state();
        state.announced_serials.clone_from(&serials);
        state.mismatch_serials.retain(|serial| serials.contains(serial));
        state.mismatch_checks.retain(|serial, _| serials.contains(serial));
        if state.mismatch_serials.is_empty() {
            state.set_mismatch_denied(None);
        }
        for serial in &serials {
            Self::schedule_mismatch_check(self, &mut state, serial);
        }
    }

    fn schedule_mismatch_check(self: &Arc<Self>, state: &mut State, serial: &str) {
        if state.mismatch_checks.contains_key(serial) || state.mismatch_serials.contains(serial) || state.stopped {
            return;
        }
        let weak = Arc::downgrade(self);
        let clock = Arc::clone(&self.dependencies.clock);
        let grace = Duration::from_nanos(self.dependencies.timing.mismatch_grace_nanoseconds);
        let checked = serial.to_owned();
        state.mismatch_checks.insert(
            serial.to_owned(),
            OwnedTask::spawn(async move {
                clock.sleep_for(grace).await;
                // On its own task: the check removes the grace's entry, which cancels its task.
                tokio::spawn(async move {
                    if let Some(inner) = weak.upgrade() {
                        inner.complete_mismatch_check(&checked).await;
                    }
                });
            }),
        );
    }

    async fn complete_mismatch_check(&self, serial: &str) {
        let waiting =
            |state: &State| state.announced_serials.contains(serial) && !state.wireless_switches.contains_key(serial);
        let unrouted = || network_route(serial, &self.dependencies.presence.current()).is_none();
        {
            let mut state = self.state();
            state.mismatch_checks.remove(serial);
            if !waiting(&state) || !unrouted() {
                return;
            }
        }
        match self.dependencies.adb.mdns_services().await {
            Ok(services) => {
                if announced_connect_service(services, serial).is_some() {
                    return;
                }
            }
            // Not proof of anything: an adb that does not answer is a different diagnostic.
            Err(error) => {
                LOG.debug(
                    "mDNS mismatch check could not read adb's services",
                    &[("device", LogValue::id(serial)), ("error", LogValue::error(&error))],
                );
                return;
            }
        }
        // The browse may have moved on while adb answered.
        let mut state = self.state();
        if !waiting(&state) || !unrouted() {
            return;
        }
        LOG.debug(
            "phone announced to the daemon but invisible to adb: adb lacks Local Network access",
            &[("device", LogValue::id(serial)), ("origin", LogValue::public("mdnsMismatch"))],
        );
        state.mismatch_serials.insert(serial.to_owned());
        state.set_mismatch_denied(Some((self.dependencies.now)()));
    }

    /// Remembers a refusal that is macOS's Local Network gate (`No route to host`).
    fn record_local_network_denial(&self, outcome: &AdbConnectOutcome) {
        if outcome.is_no_route_to_host() {
            let now = (self.dependencies.now)();
            self.state().set_local_network_denied(Some(now));
        }
    }

    fn local_network_evidence(&self) -> AndroidLocalNetworkEvidence {
        let routed = self.dependencies.presence.current().devices.iter().any(|device| {
            device
                .routes
                .iter()
                .any(|route| route.transport == DeviceTransport::Network && route.state == AdbConnectionState::Device)
        });
        if routed {
            return AndroidLocalNetworkEvidence::Reachable;
        }
        let state = self.state();
        state
            .local_network_denied_at
            .or(state.mismatch_denied_at)
            .map_or(AndroidLocalNetworkEvidence::None, AndroidLocalNetworkEvidence::Denied)
    }
}

async fn run(inner: Arc<Inner>, id: String, plan: Plan) {
    if let Err(failure) = inner.execute(&id, plan).await {
        inner.transition(&id, failure.state, None, Some(failure.diagnostic));
    }
}

/// Browses `_adb-tls-connect._tcp` from the daemon. Nothing runs while nothing is announced: each
/// announced serial gets one check after the grace period (a sleep, not a poll), and a serial is
/// checked again only when announcements change or its network route is lost.
async fn browse(weak: Weak<Inner>) {
    let Some((local_network, browser)) = weak
        .upgrade()
        .map(|inner| (Arc::clone(&inner.dependencies.local_network), Arc::clone(&inner.dependencies.service_browser)))
    else {
        return;
    };
    // No browse (no macOS prompt) until the user asked for Wi-Fi.
    local_network.wait_until_granted().await;
    let mut announcements = browser.announcements();
    while let Some(names) = announcements.next().await {
        let Some(inner) = weak.upgrade() else { return };
        inner.announcements_changed(&names);
    }
    LOG.debug("adb service browse ended", &[]);
    if let Some(inner) = weak.upgrade() {
        inner.announcements_changed(&HashSet::new());
    }
}

async fn watch_policy(weak: Weak<Inner>) {
    let Some(mut changes) = weak.upgrade().map(|inner| inner.dependencies.wireless_on_plug.changes()) else { return };
    while let Some(enabled) = changes.next().await {
        let Some(inner) = weak.upgrade() else { return };
        if enabled {
            inner.apply_to_plugged_phones(true);
        }
    }
}

async fn watch_ownership(weak: Weak<Inner>) {
    let Some(mut changes) = weak.upgrade().map(|inner| inner.dependencies.wireless_on_plug.ownership_changes()) else {
        return;
    };
    while changes.next().await.is_some() {
        let Some(inner) = weak.upgrade() else { return };
        if inner.dependencies.wireless_on_plug.is_enabled() {
            inner.apply_to_plugged_phones(false);
        }
    }
}

async fn reconnect(weak: Weak<Inner>, serial: String, address: AdbHostAddress) {
    let Some(inner) = weak.upgrade() else { return };
    match inner.dependencies.adb.connect(&address).await {
        Ok(outcome) => {
            // The likeliest place to meet a missing Local Network grant: the doctor reads it.
            inner.record_local_network_denial(&outcome);
            LOG.debug(
                "wireless reconnect",
                &[
                    ("device", LogValue::id(&serial)),
                    ("address", LogValue::private(&address)),
                    ("outcome", LogValue::public(describe(&outcome))),
                ],
            );
        }
        Err(error) => LOG.debug(
            "wireless reconnect failed",
            &[("device", LogValue::id(&serial)), ("error", LogValue::error(&error))],
        ),
    }
    inner.state().reconnects.remove(&serial);
}

fn network_route(serial_number: &str, snapshot: &AndroidPhysicalPresenceSnapshot) -> Option<DeviceId> {
    snapshot
        .devices
        .iter()
        .find(|device| {
            device.serial_number == serial_number
                && device.routes.iter().any(|route| {
                    route.transport == DeviceTransport::Network && route.state == AdbConnectionState::Device
                })
        })
        .map(|device| device.device_id.clone())
}

fn announced_connect_service(services: Vec<AdbMdnsService>, serial_number: &str) -> Option<AdbMdnsService> {
    services
        .into_iter()
        .find(|service| service.is_connect() && mdns_serial_number(&service.instance).as_deref() == Some(serial_number))
}

fn describe(outcome: &AdbConnectOutcome) -> &'static str {
    match outcome {
        AdbConnectOutcome::Connected { already_connected: true } => "already_connected",
        AdbConnectOutcome::Connected { already_connected: false } => "connected",
        AdbConnectOutcome::Failed { .. } => "failed",
    }
}

fn address_error(address: &str, error: &AdbServerError) -> [(&'static str, LogValue); 2] {
    [("address", LogValue::private(address)), ("error", LogValue::error(error))]
}

fn log_not_connected(address: &str, outcome: &AdbDisconnectOutcome) {
    if let AdbDisconnectOutcome::NotConnected { reason } = outcome {
        LOG.debug(
            "wireless disconnect: nothing was connected",
            &[("address", LogValue::private(address)), ("reason", LogValue::private(reason))],
        );
    }
}

fn failure(code: TrailErrorCode, diagnostic: PhysicalDevicePairingDiagnostic, message: &str) -> TrailError {
    TrailError::new(code, message).detail("diagnostic", diagnostic.as_str())
}

fn device_not_found(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotFound, "The physical device was not found.")
        .detail("deviceId", device_id.as_str())
}

fn invalid_address() -> TrailError {
    TrailError::new(
        TrailErrorCode::InvalidArgument,
        "An address is IPv4:port or [IPv6]:port, as the phone's wireless debugging screen shows it.",
    )
    .detail("field", "address")
    .detail("diagnostic", PhysicalDevicePairingDiagnostic::InvalidAddress.as_str())
}

fn connect_error(error: &AdbServerError) -> TrailError {
    if matches!(error, AdbServerError::ServerUnavailable { .. }) {
        return failure(
            TrailErrorCode::HostTransportUnavailable,
            PhysicalDevicePairingDiagnostic::AdbServerUnavailable,
            "The adb server is not running on port 5037.",
        );
    }
    failure(
        TrailErrorCode::DeviceNotReady,
        PhysicalDevicePairingDiagnostic::ConnectFailed,
        "The adb server did not complete the connection.",
    )
    .retryable(true)
}

fn refusal_error(outcome: &AdbConnectOutcome) -> TrailError {
    if outcome.is_no_route_to_host() {
        return failure(
            TrailErrorCode::DeviceNotReady,
            PhysicalDevicePairingDiagnostic::LocalNetworkDenied,
            AndroidWirelessPairing::LOCAL_NETWORK_MESSAGE,
        );
    }
    failure(
        TrailErrorCode::DeviceNotReady,
        PhysicalDevicePairingDiagnostic::ConnectFailed,
        "The device did not accept the connection. Check the address and that wireless debugging is on.",
    )
    .retryable(true)
}

fn address_needed() -> SafeDiagnostic {
    PhysicalDevicePairingDiagnostic::ConnectionAddressNeeded.diagnostic(
        "The device is paired but did not announce itself. Give the IP address & port its wireless debugging \
         screen shows to connect it.",
        Vec::new(),
    )
}

fn rejection(reason: &str) -> Failure {
    LOG.debug("wireless pairing rejected", &[("reason", LogValue::private(reason))]);
    if (AdbConnectOutcome::Failed { reason: reason.to_owned() }).is_no_route_to_host() {
        return Failure::failed(
            PhysicalDevicePairingDiagnostic::LocalNetworkDenied,
            AndroidWirelessPairing::LOCAL_NETWORK_MESSAGE,
            Vec::new(),
        );
    }
    Failure::failed(
        PhysicalDevicePairingDiagnostic::PairingRejected,
        "The phone refused the pairing: the code is wrong or has expired.",
        Vec::new(),
    )
}

/// The failure an adb error ends an attempt in. `fallback` names what it was doing.
fn adb_failure(error: &AdbServerError, fallback: PhysicalDevicePairingDiagnostic, stage: &str) -> Failure {
    if matches!(error, AdbServerError::ServerUnavailable { .. }) {
        return Failure::failed(
            PhysicalDevicePairingDiagnostic::AdbServerUnavailable,
            "The adb server is not running on port 5037.",
            Vec::new(),
        );
    }
    Failure::failed(fallback, "The adb server did not complete the step.", vec![DiagnosticField::new("stage", stage)])
}
