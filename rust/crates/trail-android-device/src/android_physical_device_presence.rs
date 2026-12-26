//! Live inventory of physical Android devices, pushed by the adb server.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::{mpsc, watch};
use trail_android::adb::{AdbConnectionState, AdbDeviceEntry, AdbServerClient, AdbServerError, AdbTransportKind};
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    AndroidDeviceIdentity, AndroidDeviceIdentityReader, AndroidPhysicalDeviceInventory,
    AndroidPhysicalDeviceObservation,
};

static LOG: Logger = Logger::new(Area::Android, "device");

/// Source of the adb server's device list updates (`host:track-devices-l`).
pub trait AdbDeviceTracking: Send + Sync {
    fn track_devices(&self) -> mpsc::Receiver<Result<Vec<AdbDeviceEntry>, AdbServerError>>;
}

impl AdbDeviceTracking for AdbServerClient {
    fn track_devices(&self) -> mpsc::Receiver<Result<Vec<AdbDeviceEntry>, AdbServerError>> {
        AdbServerClient::track_devices(self)
    }
}

#[async_trait]
pub trait AndroidDeviceIdentityReading: Send + Sync {
    async fn read(&self, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError>;
}

#[async_trait]
impl AndroidDeviceIdentityReading for AndroidDeviceIdentityReader {
    async fn read(&self, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError> {
        AndroidDeviceIdentityReader::read(self, adb_serial).await
    }
}

/// What the presence knows right now. `generation` grows on every change, so comparing it is the
/// cheap fingerprint discovery needs; nothing is polled.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct AndroidPhysicalPresenceSnapshot {
    pub generation: u64,
    /// False while the adb server cannot be reached; `devices` is then empty.
    pub server_reachable: bool,
    pub devices: Vec<AndroidPhysicalDeviceObservation>,
    /// Usable transports whose identity is still being read. A network transport is not in
    /// `devices` until read, so "no devices" is only final when this is zero.
    pub pending_identification: usize,
    /// True once the adb server answered a device list, or the attempt to reach it failed: before
    /// that, an empty inventory means "not asked yet", not "no devices".
    pub observed: bool,
}

impl AndroidPhysicalPresenceSnapshot {
    /// The inventory is final for now: adb answered (or is known down) and every usable transport
    /// has been identified.
    pub fn is_settled(&self) -> bool {
        self.observed && self.pending_identification == 0
    }
}

/// The current snapshot, then the latest after each change.
pub struct AndroidPhysicalPresenceUpdates {
    receiver: watch::Receiver<AndroidPhysicalPresenceSnapshot>,
}

impl AndroidPhysicalPresenceUpdates {
    /// `None` once the presence stopped.
    pub async fn next(&mut self) -> Option<AndroidPhysicalPresenceSnapshot> {
        self.receiver.changed().await.ok()?;
        Some(self.receiver.borrow_and_update().clone())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidPresenceBackoff {
    pub initial_nanoseconds: u64,
    pub maximum_nanoseconds: u64,
}

impl AndroidPresenceBackoff {
    pub const STANDARD: Self = Self { initial_nanoseconds: 250_000_000, maximum_nanoseconds: 5_000_000_000 };
    /// Identity reads of a usable transport whose read failed: one `getprop` per step at most every
    /// 15 s, for as long as the transport stays usable.
    pub const IDENTITY_READ: Self = Self { initial_nanoseconds: 500_000_000, maximum_nanoseconds: 15_000_000_000 };

    fn doubled(self, delay: u64) -> u64 {
        delay.saturating_mul(2).min(self.maximum_nanoseconds)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct TransportKey {
    adb_serial: String,
    transport_id: Option<String>,
}

impl TransportKey {
    fn of(entry: &AdbDeviceEntry) -> Self {
        Self { adb_serial: entry.serial.clone(), transport_id: entry.transport_id().map(str::to_owned) }
    }
}

struct State {
    entries: Vec<AdbDeviceEntry>,
    identities: HashMap<TransportKey, AndroidDeviceIdentity>,
    pending_reads: HashSet<TransportKey>,
    /// Transports whose first identity read failed while they stayed usable: read again with
    /// backoff, out of `pending_reads` so discovery does not wait on them.
    retrying_reads: HashSet<TransportKey>,
    /// Set by `stop()`: a presence that stopped never tracks again (the adapter shut down).
    stopped: bool,
    /// `None` once stopped, which ends every subscription.
    snapshots: Option<watch::Sender<AndroidPhysicalPresenceSnapshot>>,
    last: AndroidPhysicalPresenceSnapshot,
    tracking: Option<OwnedTask<()>>,
}

impl State {
    /// The transport is still listed and usable: an identity read for it is worth keeping.
    fn is_usable(&self, key: &TransportKey) -> bool {
        self.entries.iter().any(|entry| TransportKey::of(entry) == *key && entry.state == AdbConnectionState::Device)
    }

    fn publish(&mut self, reachable: bool) {
        let by_serial: HashMap<String, AndroidDeviceIdentity> =
            self.identities.iter().map(|(key, identity)| (key.adb_serial.clone(), identity.clone())).collect();
        let devices = AndroidPhysicalDeviceInventory::observe(&self.entries, &by_serial);
        let pending = self.pending_reads.len();
        if devices == self.last.devices
            && reachable == self.last.server_reachable
            && pending == self.last.pending_identification
            && self.last.observed
        {
            return;
        }
        self.last = AndroidPhysicalPresenceSnapshot {
            generation: self.last.generation + 1,
            server_reachable: reachable,
            devices,
            pending_identification: pending,
            observed: true,
        };
        if let Some(snapshots) = &self.snapshots {
            snapshots.send_replace(self.last.clone());
        }
    }
}

struct Inner {
    tracker: Arc<dyn AdbDeviceTracking>,
    identity_reader: Arc<dyn AndroidDeviceIdentityReading>,
    backoff: AndroidPresenceBackoff,
    identity_backoff: AndroidPresenceBackoff,
    clock: SharedClock,
    state: Mutex<State>,
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// Live inventory of physical Android devices, pushed by the adb server.
///
/// Subscribes to `track-devices-l`, reads the identity of each usable transport once (keyed by
/// adb serial and transport id, which changes on every reconnect), and republishes the inventory
/// on every change. When the server goes away it reconnects with backoff; it never starts the
/// server itself.
pub struct AndroidPhysicalDevicePresence {
    inner: Arc<Inner>,
}

impl Default for AndroidPhysicalDevicePresence {
    fn default() -> Self {
        Self::new(
            Arc::new(AdbServerClient::default()),
            Arc::new(AndroidDeviceIdentityReader::default()),
            AndroidPresenceBackoff::STANDARD,
            AndroidPresenceBackoff::IDENTITY_READ,
            ContinuousRuntimeClock::shared(),
        )
    }
}

impl AndroidPhysicalDevicePresence {
    /// Identity reads: one `getprop` round trip, bounded. A failed read is retried with doubling
    /// delays, capped, for as long as its transport stays usable: `track-devices` pushes only
    /// changes, so a read that gave up would leave the device `device_not_ready` until the cable
    /// is replugged (seen with the USB debugging prompt still on screen).
    pub(crate) const IDENTITY_READ_TIMEOUT: Duration = Duration::from_secs(3);

    pub fn new(
        tracker: Arc<dyn AdbDeviceTracking>,
        identity_reader: Arc<dyn AndroidDeviceIdentityReading>,
        backoff: AndroidPresenceBackoff,
        identity_backoff: AndroidPresenceBackoff,
        clock: SharedClock,
    ) -> Self {
        let state = State {
            entries: Vec::new(),
            identities: HashMap::new(),
            pending_reads: HashSet::new(),
            retrying_reads: HashSet::new(),
            stopped: false,
            snapshots: Some(watch::Sender::new(AndroidPhysicalPresenceSnapshot::default())),
            last: AndroidPhysicalPresenceSnapshot::default(),
            tracking: None,
        };
        Self {
            inner: Arc::new(Inner {
                tracker,
                identity_reader,
                backoff,
                identity_backoff,
                clock,
                state: Mutex::new(state),
            }),
        }
    }

    /// Starts tracking; does nothing once `stop()` ran.
    pub fn start(&self) {
        let mut state = self.inner.state();
        if state.tracking.is_some() || state.stopped {
            return;
        }
        state.tracking = Some(OwnedTask::spawn(track(Arc::clone(&self.inner))));
    }

    pub fn stop(&self) {
        let mut state = self.inner.state();
        state.stopped = true;
        state.tracking = None;
        state.snapshots = None;
    }

    pub fn current(&self) -> AndroidPhysicalPresenceSnapshot {
        self.inner.state().last.clone()
    }

    /// The first settled snapshot (see `is_settled`), or the current one once `timeout` passes:
    /// discovery right after start must not report "no devices" only because adb has not answered
    /// yet, and must not hang on a server that never answers.
    pub async fn settled(&self, timeout: Duration) -> AndroidPhysicalPresenceSnapshot {
        let current = self.current();
        if current.is_settled() {
            return current;
        }
        let mut updates = self.updates();
        let first_settled = async {
            while let Some(update) = updates.next().await {
                if update.is_settled() {
                    return Some(update);
                }
            }
            None
        };
        let found = tokio::select! {
            found = first_settled => found,
            () = self.inner.clock.sleep_for(timeout) => None,
        };
        found.unwrap_or_else(|| self.current())
    }

    /// The current snapshot, then one per change.
    pub fn updates(&self) -> AndroidPhysicalPresenceUpdates {
        let state = self.inner.state();
        let mut receiver = match &state.snapshots {
            Some(snapshots) => snapshots.subscribe(),
            None => watch::channel(state.last.clone()).1,
        };
        receiver.mark_changed();
        AndroidPhysicalPresenceUpdates { receiver }
    }
}

async fn track(inner: Arc<Inner>) {
    let mut delay = inner.backoff.initial_nanoseconds;
    loop {
        let mut updates = inner.tracker.track_devices();
        let mut failure = None;
        while let Some(update) = updates.recv().await {
            match update {
                Ok(update) => {
                    delay = inner.backoff.initial_nanoseconds;
                    apply(&inner, update, true);
                }
                Err(error) => {
                    failure = Some(error);
                    break;
                }
            }
        }
        match failure {
            None => LOG.debug("adb_track_devices_ended", &[]),
            Some(error) => LOG.debug("adb_track_devices_failed", &[("error", LogValue::error(&error))]),
        }
        apply(&inner, Vec::new(), false);
        inner.clock.sleep_for(Duration::from_nanos(delay)).await;
        delay = inner.backoff.doubled(delay);
    }
}

fn apply(inner: &Arc<Inner>, update: Vec<AdbDeviceEntry>, reachable: bool) {
    let mut state = inner.state();
    if state.stopped {
        return;
    }
    let present: HashSet<TransportKey> = update.iter().map(TransportKey::of).collect();
    state.identities.retain(|key, _| present.contains(key));
    for entry in &update {
        if entry.state != AdbConnectionState::Device || entry.transport_kind() == AdbTransportKind::Emulator {
            continue;
        }
        let key = TransportKey::of(entry);
        if state.identities.contains_key(&key)
            || state.pending_reads.contains(&key)
            || state.retrying_reads.contains(&key)
        {
            continue;
        }
        state.pending_reads.insert(key.clone());
        tokio::spawn(read_identity(Arc::clone(inner), key));
    }
    state.entries = update;
    state.publish(reachable);
}

async fn read_identity(inner: Arc<Inner>, key: TransportKey) {
    let mut delay = inner.identity_backoff.initial_nanoseconds;
    let mut attempt = 0u32;
    loop {
        match bounded_identity_read(&inner, &key.adb_serial).await {
            Ok(identity) => {
                let mut state = inner.state();
                if state.is_usable(&key) {
                    state.identities.insert(key.clone(), identity);
                }
                break;
            }
            Err(error) => LOG.debug(
                "android_identity_read_failed",
                &[
                    ("serial", LogValue::private(&key.adb_serial)),
                    ("attempt", LogValue::public(attempt)),
                    ("error", LogValue::error(&error)),
                ],
            ),
        }
        let give_up = {
            let mut state = inner.state();
            // The first failure settles discovery; later reads run in the background.
            if state.pending_reads.remove(&key) {
                state.retrying_reads.insert(key.clone());
                let reachable = state.last.server_reachable;
                state.publish(reachable);
            }
            state.stopped || !state.is_usable(&key)
        };
        attempt = attempt.saturating_add(1);
        if give_up {
            break;
        }
        inner.clock.sleep_for(Duration::from_nanos(delay)).await;
        delay = inner.identity_backoff.doubled(delay);
        let state = inner.state();
        if state.stopped || !state.is_usable(&key) {
            break;
        }
    }
    let mut state = inner.state();
    state.pending_reads.remove(&key);
    state.retrying_reads.remove(&key);
    let reachable = state.last.server_reachable;
    state.publish(reachable);
}

async fn bounded_identity_read(inner: &Inner, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError> {
    tokio::select! {
        identity = inner.identity_reader.read(adb_serial) => identity,
        () = inner.clock.sleep_for(AndroidPhysicalDevicePresence::IDENTITY_READ_TIMEOUT) => {
            Err(AdbServerError::ProtocolViolation { detail: "identity read timed out".to_owned() })
        }
    }
}
