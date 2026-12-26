//! Keeping a device in use while the user asks for it, and the signals the use axis rides on.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use tokio::sync::{Notify, watch};
use tokio_util::sync::CancellationToken;
use trail_base::{
    Buffering, DeviceId, EventSender, EventStream, OnDrop, RetryBackoff, SharedClock, TrailError, TrailErrorCode,
    TrailResult, event_stream, runtime_deadline,
};
use trail_device::DeviceObservedState;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{DeviceUsageState, SessionOwnerRequest};

use super::passive_session_access::SessionGenerationEvent;
use super::session_handle::SessionHandle;
use super::slot_task::SlotTask;

static LOG: Logger = Logger::new(Area::Runtime, "session");
static USE_LOG: Logger = Logger::new(Area::Runtime, "device-use");

type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;
/// The Session generations of a device, as they begin and end.
type GenerationsOf = Arc<dyn Fn(&DeviceId) -> EventStream<SessionGenerationEvent> + Send + Sync>;

/// What the keeper needs from the Runtime, as closures so the keeper stays independent of it.
#[derive(Clone)]
pub(crate) struct DeviceUsageKeeperHost {
    /// Opens the keeper's lease (`RuntimeCoordinator::open_session`), unless the keeper's task was
    /// asked to stop (the token).
    pub(crate) open_session: Arc<
        dyn Fn(DeviceId, SessionOwnerRequest, CancellationToken) -> BoxFuture<TrailResult<SessionHandle>> + Send + Sync,
    >,
    /// The Session generations of a device (`SessionGenerationHub::stream`).
    pub(crate) generations: GenerationsOf,
    /// The device's power read from memory (`SessionAdapter::live_power_state`).
    pub(crate) live_power: Arc<dyn Fn(DeviceId) -> BoxFuture<Option<DeviceObservedState>> + Send + Sync>,
    /// Whether a Session drop right now is an expected, brief transport switch (an iPhone's USB
    /// reconfiguration for its first mirror) that should reopen quietly without flashing
    /// `Reconnecting`.
    pub(crate) expects_transient_reconnect: Arc<dyn Fn(DeviceId) -> BoxFuture<bool> + Send + Sync>,
    /// A fresh owner for the keeper's lease.
    pub(crate) make_owner: Arc<dyn Fn() -> TrailResult<SessionOwnerRequest> + Send + Sync>,
    /// The request is gone for good (another Trail holds the device): the slot's side of it.
    pub(crate) request_ended: Arc<dyn Fn(&DeviceId) + Send + Sync>,
}

/// Where a request stands for whoever waits for it to settle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum DeviceUsageOutcome {
    InUse,
    Failed(TrailErrorCode),
    /// Another Trail holds the device: the request was dropped.
    Rejected(TrailError),
    /// The request ended (Stop) before it settled.
    Withdrawn,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DeviceUsageEntry {
    pub(crate) state: DeviceUsageState,
    pub(crate) failure_code: Option<TrailErrorCode>,
    /// The `reason` detail of the error that settled the request as failed, when it named one.
    pub(crate) failure_reason: Option<String>,
}

impl DeviceUsageEntry {
    fn new(state: DeviceUsageState, failure_code: Option<TrailErrorCode>) -> Self {
        Self { state, failure_code, failure_reason: None }
    }
}

struct Record {
    entry: DeviceUsageEntry,
    epoch: u64,
    task: Option<SlotTask>,
    /// True while a device transition needs the Session's owners gone (`let_go`).
    let_go: Arc<watch::Sender<bool>>,
}

#[derive(Default)]
struct KeeperState {
    records: HashMap<DeviceId, Record>,
    rejections: HashMap<DeviceId, TrailError>,
    next_epoch: u64,
    stopped: bool,
}

/// How the keeper paces its reconnection.
#[derive(Clone)]
pub(crate) struct DeviceUsageKeeperTiming {
    pub(crate) reconnect_interval_nanoseconds: u64,
    pub(crate) reconnect_ceiling_nanoseconds: u64,
    pub(crate) stable_session_nanoseconds: u64,
    pub(crate) give_up_nanoseconds: u64,
    /// A draw in `0..1` for the jitter of each delay; `None` draws at random.
    pub(crate) random: Option<Arc<dyn Fn() -> f64 + Send + Sync>>,
}

/// Keeps the Session of every physical device the user asked to use
/// (`RuntimeCoordinator::use_device`).
///
/// The request is the daemon's, in memory only: a CLI that used a device and exited, or a Desktop
/// that closed, leaves the device in use. For each requested device one task holds a lease of the
/// daemon's own (`SessionClientKind::Daemon`, operation `device.use`, never counted as a client),
/// so the Session outlives its clients, and brings the Session back when it ends while the request
/// stands (cable pulled, network dropped, the device rebooted). Without a request nothing here
/// opens anything.
pub(crate) struct DeviceUsageKeeper {
    me: Weak<DeviceUsageKeeper>,
    host: DeviceUsageKeeperHost,
    clock: SharedClock,
    timing: DeviceUsageKeeperTiming,
    signal: Arc<DeviceAvailabilitySignal>,
    changes: Arc<UsageChangeHub>,
    state: Mutex<KeeperState>,
}

impl DeviceUsageKeeper {
    /// How long a quiet transient reconnect keeps showing `InUse` before surfacing
    /// `Reconnecting`.
    const TRANSIENT_RECONNECT_GRACE_NANOSECONDS: u64 = 6_000_000_000;
    /// Short pause between immediate open retries while a USB reconfiguration settles.
    const TRANSIENT_RETRY_PAUSE_NANOSECONDS: u64 = 250_000_000;
    /// Share of each reconnection delay drawn at random and cut off it, so devices that dropped
    /// together do not retry together.
    const RECONNECT_JITTER: f64 = 0.2;

    pub(crate) fn new(
        host: DeviceUsageKeeperHost,
        clock: SharedClock,
        timing: DeviceUsageKeeperTiming,
        signal: Arc<DeviceAvailabilitySignal>,
        changes: Arc<UsageChangeHub>,
    ) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            host,
            clock,
            timing,
            signal,
            changes,
            state: Mutex::new(KeeperState::default()),
        })
    }

    fn lock(&self) -> MutexGuard<'_, KeeperState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The requests the keeper holds now.
    pub(crate) fn entries(&self) -> HashMap<DeviceId, DeviceUsageEntry> {
        self.lock().records.iter().map(|(device_id, record)| (device_id.clone(), record.entry.clone())).collect()
    }

    pub(crate) fn entry(&self, device_id: &DeviceId) -> Option<DeviceUsageEntry> {
        self.lock().records.get(device_id).map(|record| record.entry.clone())
    }

    /// Records a use request and starts keeping the device's Session. A running request is left
    /// alone; a failed one starts again (the user tried again).
    pub(crate) fn request(&self, device_id: &DeviceId) {
        {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            if state.records.get(device_id).is_some_and(|existing| existing.entry.state != DeviceUsageState::Failed) {
                return;
            }
            state.rejections.remove(device_id);
            state.next_epoch = state.next_epoch.wrapping_add(1);
            let epoch = state.next_epoch;
            if let Some(task) = state.records.get(device_id).and_then(|record| record.task.as_ref()) {
                task.cancel();
            }
            let keeper = self.me.clone();
            let kept = device_id.clone();
            let let_go = Arc::new(watch::Sender::new(false));
            let asked_to_let_go = let_go.subscribe();
            let task = SlotTask::spawn(move |cancel| async move {
                let Some(keeper) = keeper.upgrade() else { return };
                // A withdrawal ends the loop where it waits; the lease it holds closes with it.
                tokio::select! {
                    biased;
                    () = cancel.cancelled() => {}
                    () = keeper.keep(&kept, epoch, asked_to_let_go, &cancel) => {}
                }
            });
            state.records.insert(
                device_id.clone(),
                Record {
                    entry: DeviceUsageEntry::new(DeviceUsageState::Opening, None),
                    epoch,
                    task: Some(task),
                    let_go,
                },
            );
        }
        LOG.notice("Device use requested", &[("device", LogValue::public(device_id.clone()))]);
        self.changes.notify();
    }

    /// Ends the request: the keeper's lease closes and nothing reopens. With `await_teardown` the
    /// call returns once the lease is closed.
    pub(crate) async fn withdraw(&self, device_id: &DeviceId, await_teardown: bool) {
        let Some(record) = self.lock().records.remove(device_id) else { return };
        if let Some(task) = &record.task {
            task.cancel();
        }
        LOG.notice("Device use ended", &[("device", LogValue::public(device_id.clone()))]);
        self.changes.notify();
        if await_teardown && let Some(task) = record.task {
            task.value().await;
        }
    }

    /// Closes the lease of `device_id` and keeps its request, so a restart does not wait for an
    /// owner that only it can end. The Session reopens after the returned guard is dropped.
    pub(crate) fn let_go(&self, device_id: &DeviceId) -> Option<OnDrop<impl FnOnce() + use<>>> {
        let let_go = self.lock().records.get(device_id)?.let_go.clone();
        let_go.send_replace(true);
        Some(OnDrop::new(move || {
            let_go.send_replace(false);
        }))
    }

    /// Ends every request, refuses new ones and waits for the leases to close (shutdown).
    pub(crate) async fn stop_all(&self) {
        let all: Vec<Record> = {
            let mut state = self.lock();
            state.stopped = true;
            state.records.drain().map(|(_, record)| record).collect()
        };
        for task in all.iter().filter_map(|record| record.task.as_ref()) {
            task.cancel();
        }
        if !all.is_empty() {
            self.changes.notify();
        }
        for task in all.iter().filter_map(|record| record.task.as_ref()) {
            task.value().await;
        }
    }

    /// Where the request of `device_id` settled, `None` while it is still opening or
    /// reconnecting.
    pub(crate) fn outcome(&self, device_id: &DeviceId) -> Option<DeviceUsageOutcome> {
        let state = self.lock();
        let Some(record) = state.records.get(device_id) else {
            return Some(
                state
                    .rejections
                    .get(device_id)
                    .cloned()
                    .map_or(DeviceUsageOutcome::Withdrawn, DeviceUsageOutcome::Rejected),
            );
        };
        match record.entry.state {
            DeviceUsageState::InUse => Some(DeviceUsageOutcome::InUse),
            DeviceUsageState::Failed => {
                Some(DeviceUsageOutcome::Failed(record.entry.failure_code.unwrap_or(TrailErrorCode::Internal)))
            }
            DeviceUsageState::Free | DeviceUsageState::Opening | DeviceUsageState::Reconnecting => None,
        }
    }

    // MARK: - One device

    fn next_delay(&self, backoff: &mut RetryBackoff) -> u64 {
        match &self.timing.random {
            Some(random) => backoff.next_delay_with(random()),
            None => backoff.next_delay(),
        }
    }

    async fn keep(
        &self,
        device_id: &DeviceId,
        epoch: u64,
        mut asked_to_let_go: watch::Receiver<bool>,
        cancel: &CancellationToken,
    ) {
        let clock = self.clock.as_ref();
        let mut had_session = false;
        let mut must_wait = false;
        let mut last_try_failed = false;
        // The device read not started since the Session was lost (cable out, reboot): its return
        // is what makes the next try an opening rather than a reconnection.
        let mut was_away = false;
        // Quietly reopening an expected brief USB mode switch: keep `InUse` until this deadline.
        let mut quiet_reconnect_deadline: Option<u64> = None;
        // Tries that fail, or Sessions that do not last, wait for a growing delay (5 s doubling to
        // the ceiling, with jitter) instead of hammering a tunnel that keeps dropping. Only a
        // Session that stayed open `stable_session_nanoseconds` starts the delay over.
        let mut backoff = RetryBackoff::new(
            self.timing.reconnect_interval_nanoseconds,
            self.timing.reconnect_ceiling_nanoseconds,
            Self::RECONNECT_JITTER,
        );
        // Until when the next try waits. While set, a signal ends the wait only for a device that
        // came back from being away; `None` with `must_wait` is the wait of a device that is away.
        let mut backoff_deadline: Option<u64> = None;
        // When the run of tries without a stable Session began. Time the device is away does not
        // count: being away is not a failure.
        let mut tries_started_at: Option<u64> = None;
        // When the device was last read away during a run of tries: that stretch is added back to
        // `tries_started_at` when it returns, so time away pauses the give-up clock without
        // resetting it (a tunnel that drops in a loop also reads away for a moment each time).
        let mut away_since: Option<u64> = None;
        // The earliest next try after a failure or a short Session. Unlike `backoff_deadline` it
        // survives the device reading away: a device that drops and returns in a loop still waits
        // its delay, while one away for longer than the delay tries as soon as it is back.
        let mut not_before: Option<u64> = None;
        // The signal counter as of the last look at the device: a signal after it is never lost,
        // even one that lands between publishing a state and waiting for it.
        let mut seen = self.signal.current();
        while self.is_current(device_id, epoch) {
            if let Some(deadline) = quiet_reconnect_deadline
                && clock.now() >= deadline
            {
                quiet_reconnect_deadline = None;
                self.set(device_id, epoch, DeviceUsageState::Reconnecting);
            }
            if must_wait {
                if let Some(deadline) = quiet_reconnect_deadline {
                    let remaining = deadline.saturating_sub(clock.now());
                    self.wait_for_availability(
                        seen,
                        Some(Self::TRANSIENT_RETRY_PAUSE_NANOSECONDS.min(remaining.max(1))),
                    )
                    .await;
                } else if let Some(deadline) = backoff_deadline {
                    // A signal with the device still there (or unreadable) is no reason to try
                    // sooner: the wait ends at the deadline unless the device is read as away,
                    // which the checks below turn into the wait for its return.
                    while clock.now() < deadline {
                        self.wait_for_availability(seen, Some(deadline - clock.now())).await;
                        if !self.is_current(device_id, epoch) {
                            return;
                        }
                        if clock.now() >= deadline {
                            break;
                        }
                        seen = self.signal.current();
                        if let Some(power) = (self.host.live_power)(device_id.clone()).await
                            && power != DeviceObservedState::Started
                        {
                            break;
                        }
                    }
                    backoff_deadline = None;
                } else {
                    self.wait_for_availability(seen, None).await;
                }
                if !self.is_current(device_id, epoch) {
                    return;
                }
            }
            seen = self.signal.current();
            let power = if had_session || must_wait { (self.host.live_power)(device_id.clone()).await } else { None };
            if (had_session || must_wait)
                && let Some(power) = power
                && power != DeviceObservedState::Started
            {
                // Only a device that reads started is worth a try (an adapter with no cheap read
                // answers `None` and is tried on every interval). Not there: wait for the host to
                // say it came back.
                if quiet_reconnect_deadline.is_none() {
                    self.set(
                        device_id,
                        epoch,
                        if had_session { DeviceUsageState::Reconnecting } else { DeviceUsageState::Opening },
                    );
                }
                was_away = true;
                must_wait = true;
                backoff_deadline = None;
                if tries_started_at.is_some() && away_since.is_none() {
                    away_since = Some(clock.now());
                }
                continue;
            }
            if let Some(away) = away_since.take() {
                let away_for = clock.now().wrapping_sub(away);
                if let Some(start) = tries_started_at {
                    tries_started_at = Some(start.wrapping_add(away_for));
                }
                if away_for >= self.timing.reconnect_ceiling_nanoseconds {
                    // Away for longer than the longest delay: a new stretch, not the same loop.
                    backoff.reset();
                    not_before = None;
                }
            }
            if let Some(earliest) = not_before {
                // Back from away (or woken) before the delay of the last failure ran out: wait the
                // rest.
                while clock.now() < earliest {
                    self.wait_for_availability(self.signal.current(), Some(earliest - clock.now())).await;
                    if !self.is_current(device_id, epoch) {
                        return;
                    }
                }
                not_before = None;
                seen = self.signal.current();
            }
            // The device came back after being away (it reads started again): the first try shows
            // as opening, as the first open does. A Session lost with the device still there, a
            // try that failed, or an adapter that cannot tell keep it reconnecting until one
            // succeeds.
            if quiet_reconnect_deadline.is_none() {
                let opens_now =
                    !had_session || (power == Some(DeviceObservedState::Started) && was_away && !last_try_failed);
                self.set(
                    device_id,
                    epoch,
                    if opens_now { DeviceUsageState::Opening } else { DeviceUsageState::Reconnecting },
                );
            }
            if tries_started_at.is_none() {
                tries_started_at = Some(clock.now());
            }
            let mut generations = (self.host.generations)(device_id);
            let opened = match (self.host.make_owner)() {
                Ok(owner) => (self.host.open_session)(device_id.clone(), owner, cancel.clone()).await,
                Err(error) => Err(error),
            };
            let handle = match opened {
                Ok(handle) => handle,
                Err(error) => {
                    if !self.is_current(device_id, epoch) {
                        return;
                    }
                    if self.handle_open_failure(&error, device_id, epoch) {
                        return;
                    }
                    last_try_failed = true;
                    must_wait = true;
                    if self.give_up_if_exhausted(device_id, epoch, tries_started_at, error.code) {
                        return;
                    }
                    backoff_deadline = Some(runtime_deadline(self.next_delay(&mut backoff), clock));
                    not_before = backoff_deadline;
                    continue;
                }
            };
            if !self.is_current(device_id, epoch) {
                handle.close();
                return;
            }
            had_session = true;
            last_try_failed = false;
            was_away = false;
            quiet_reconnect_deadline = None;
            self.set(device_id, epoch, DeviceUsageState::InUse);
            let opened_at = clock.now();
            tokio::select! {
                () = Self::wait_for_end(&handle, &mut generations) => {}
                Ok(_) = asked_to_let_go.wait_for(|asked| *asked) => {}
            }
            handle.close();
            if !self.is_current(device_id, epoch) {
                return;
            }
            let expected_brief = (self.host.expects_transient_reconnect)(device_id.clone()).await;
            if expected_brief {
                USE_LOG.debug(
                    "Device use reopening quietly after expected USB reconfiguration",
                    &[("device", LogValue::public(device_id.clone()))],
                );
                quiet_reconnect_deadline = Some(runtime_deadline(Self::TRANSIENT_RECONNECT_GRACE_NANOSECONDS, clock));
                must_wait = false;
            } else {
                LOG.notice("Device use lost its Session", &[("device", LogValue::public(device_id.clone()))]);
                self.set(device_id, epoch, DeviceUsageState::Reconnecting);
                // A Session that stayed open long enough was a good one (a route move to the
                // cable, a transient drop): the backoff starts over and it reopens now. One that
                // ended sooner (a loop) waits the next backoff delay.
                if clock.now().wrapping_sub(opened_at) >= self.timing.stable_session_nanoseconds {
                    backoff.reset();
                    tries_started_at = None;
                    away_since = None;
                    backoff_deadline = None;
                    not_before = None;
                    must_wait = false;
                } else {
                    if self.give_up_if_exhausted(
                        device_id,
                        epoch,
                        tries_started_at,
                        TrailErrorCode::HostTransportUnavailable,
                    ) {
                        return;
                    }
                    backoff_deadline = Some(runtime_deadline(self.next_delay(&mut backoff), clock));
                    not_before = backoff_deadline;
                    must_wait = true;
                }
            }
        }
    }

    /// Settles the request as failed once the device has been present for `give_up_nanoseconds`
    /// without holding a stable Session. Returns whether the task is done.
    fn give_up_if_exhausted(&self, device_id: &DeviceId, epoch: u64, since: Option<u64>, code: TrailErrorCode) -> bool {
        let Some(start) = since else { return false };
        if self.clock.now().wrapping_sub(start) < self.timing.give_up_nanoseconds {
            return false;
        }
        let gave_up = {
            let mut state = self.lock();
            match state.records.get_mut(device_id).filter(|record| record.epoch == epoch) {
                Some(record) => {
                    record.entry = DeviceUsageEntry::new(DeviceUsageState::Failed, Some(code));
                    record.task = None;
                    true
                }
                None => false,
            }
        };
        if gave_up {
            LOG.notice(
                "Device use gave up",
                &[("device", LogValue::public(device_id.clone())), ("code", LogValue::public(code))],
            );
            self.changes.notify();
        }
        true
    }

    /// Returns whether the task is done (the request ended or settled as failed).
    fn handle_open_failure(&self, error: &TrailError, device_id: &DeviceId, epoch: u64) -> bool {
        USE_LOG.debug(
            "open_failed",
            &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(error))],
        );
        if error.code == TrailErrorCode::DeviceInUse {
            // Another Trail holds the device: the request cannot stand (and must not reopen).
            {
                let mut state = self.lock();
                if state.records.get(device_id).is_some_and(|record| record.epoch == epoch) {
                    state.records.remove(device_id);
                    state.rejections.insert(device_id.clone(), error.clone());
                }
            }
            (self.host.request_ended)(device_id);
            LOG.notice(
                "Device use dropped, another Trail holds the device",
                &[("device", LogValue::public(device_id.clone()))],
            );
            self.changes.notify();
            return true;
        }
        if error.retryable {
            return false;
        }
        let failed = {
            let mut state = self.lock();
            match state.records.get_mut(device_id).filter(|record| record.epoch == epoch) {
                Some(record) => {
                    record.entry = DeviceUsageEntry {
                        state: DeviceUsageState::Failed,
                        failure_code: Some(error.code),
                        failure_reason: error.detail_value("reason").map(str::to_owned),
                    };
                    record.task = None;
                    true
                }
                None => false,
            }
        };
        if failed {
            LOG.notice(
                "Device use failed",
                &[("device", LogValue::public(device_id.clone())), ("code", LogValue::public(error.code))],
            );
            self.changes.notify();
        }
        true
    }

    async fn wait_for_end(handle: &SessionHandle, generations: &mut EventStream<SessionGenerationEvent>) {
        let session_id = handle.access().session_id().to_owned();
        let generation = handle.access().generation();
        while let Some(event) = generations.next().await {
            if let SessionGenerationEvent::Ending { session_id: ending_id, generation: ending_generation } = event
                && ending_id == session_id
                && ending_generation == generation
            {
                return;
            }
        }
    }

    async fn wait_for_availability(&self, seen: u64, timeout_nanoseconds: Option<u64>) {
        let interval = timeout_nanoseconds.unwrap_or(self.timing.reconnect_interval_nanoseconds);
        let deadline = runtime_deadline(interval, self.clock.as_ref());
        tokio::select! {
            () = self.clock.sleep_until(deadline) => {}
            () = self.signal.wait(seen) => {}
        }
    }

    fn is_current(&self, device_id: &DeviceId, epoch: u64) -> bool {
        self.lock().records.get(device_id).is_some_and(|record| record.epoch == epoch)
    }

    fn set(&self, device_id: &DeviceId, epoch: u64, usage: DeviceUsageState) {
        {
            let mut state = self.lock();
            let Some(record) = state.records.get_mut(device_id).filter(|record| record.epoch == epoch) else { return };
            if record.entry.state == usage {
                return;
            }
            record.entry = DeviceUsageEntry::new(usage, None);
        }
        LOG.notice(
            "Device use state changed",
            &[("device", LogValue::public(device_id.clone())), ("state", LogValue::public(usage.as_str()))],
        );
        self.changes.notify();
    }
}

/// A counter the host bumps when a device may have come back (the catalog or a holder changed), so
/// a reconnecting device tries at once instead of at its next interval.
#[derive(Default)]
pub(crate) struct DeviceAvailabilitySignal {
    generation: Mutex<u64>,
    changed: Notify,
}

impl DeviceAvailabilitySignal {
    pub(crate) fn current(&self) -> u64 {
        *self.generation.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn notify(&self) {
        {
            let mut generation = self.generation.lock().unwrap_or_else(PoisonError::into_inner);
            *generation = generation.wrapping_add(1);
        }
        self.changed.notify_waiters();
    }

    /// Returns once `notify` ran after `seen` was read.
    pub(crate) async fn wait(&self, seen: u64) {
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.current() != seen {
                return;
            }
            notified.await;
        }
    }
}

#[derive(Default)]
struct HubState {
    observers: HashMap<u64, EventSender<()>>,
    next_id: u64,
}

/// A payload-free change signal (`RuntimeCoordinator::usage_changes`, `session_openings`) for any
/// number of observers, each holding at most one pending tick.
#[derive(Default)]
pub(crate) struct UsageChangeHub {
    state: Arc<Mutex<HubState>>,
}

fn lock_hub(state: &Mutex<HubState>) -> MutexGuard<'_, HubState> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl UsageChangeHub {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn stream(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = lock_hub(&self.state);
            state.next_id = state.next_id.wrapping_add(1);
            let id = state.next_id;
            state.observers.insert(id, sender.clone());
            id
        };
        let weak: Weak<Mutex<HubState>> = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            let Some(state) = weak.upgrade() else { return };
            // The sender removed here is dropped after the lock: dropping it touches the stream.
            let removed = lock_hub(&state).observers.remove(&id);
            drop(removed);
        });
        stream
    }

    pub(crate) fn notify(&self) {
        let all: Vec<EventSender<()>> = lock_hub(&self.state).observers.values().cloned().collect();
        for observer in all {
            observer.send(());
        }
    }

    pub(crate) fn finish(&self) {
        let all: Vec<EventSender<()>> = lock_hub(&self.state).observers.drain().map(|(_, observer)| observer).collect();
        for observer in all {
            observer.finish();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use trail_base::testing::FakeRuntimeClock;
    use trail_base::{DeviceNamespace, RuntimeClock};
    use trail_runtime::SessionClientKind;

    use super::*;

    const SECOND: u64 = 1_000_000_000;

    /// A keeper whose opens always fail with a retryable error, on a manual clock, with no jitter.
    struct KeeperRig {
        device_id: DeviceId,
        clock: Arc<FakeRuntimeClock>,
        signal: Arc<DeviceAvailabilitySignal>,
        opens: Arc<Mutex<Vec<u64>>>,
        power: Arc<Mutex<Option<DeviceObservedState>>>,
        power_reads: Arc<AtomicUsize>,
        keeper: Arc<DeviceUsageKeeper>,
    }

    impl KeeperRig {
        fn new() -> Self {
            let device_id = DeviceId::new(DeviceNamespace::IosDevice, "usage-iphone").unwrap();
            let clock = Arc::new(FakeRuntimeClock::new(0));
            let signal = Arc::new(DeviceAvailabilitySignal::default());
            let opens = Arc::new(Mutex::new(Vec::new()));
            let power = Arc::new(Mutex::new(None));
            let power_reads = Arc::new(AtomicUsize::new(0));
            let host = DeviceUsageKeeperHost {
                open_session: {
                    let (clock, opens) = (clock.clone(), opens.clone());
                    Arc::new(move |_, _, _| {
                        opens.lock().unwrap().push(clock.now());
                        Box::pin(async {
                            Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The tunnel dropped.").retryable(true))
                        })
                    })
                },
                generations: Arc::new(|_| {
                    let (sender, stream) = event_stream(Buffering::Unbounded);
                    sender.finish();
                    stream
                }),
                live_power: {
                    let (power, power_reads) = (power.clone(), power_reads.clone());
                    Arc::new(move |_| {
                        power_reads.fetch_add(1, Ordering::SeqCst);
                        let state = *power.lock().unwrap();
                        Box::pin(async move { state })
                    })
                },
                expects_transient_reconnect: Arc::new(|_| Box::pin(async { false })),
                make_owner: Arc::new(|| {
                    SessionOwnerRequest::new(SessionClientKind::Test, "usage-test", "device.use", "usage-test", None)
                }),
                request_ended: Arc::new(|_| {}),
            };
            let keeper = DeviceUsageKeeper::new(
                host,
                clock.clone(),
                DeviceUsageKeeperTiming {
                    reconnect_interval_nanoseconds: 5 * SECOND,
                    reconnect_ceiling_nanoseconds: 60 * SECOND,
                    stable_session_nanoseconds: 30 * SECOND,
                    give_up_nanoseconds: 600 * SECOND,
                    random: Some(Arc::new(|| 0.0)),
                },
                signal.clone(),
                Arc::new(UsageChangeHub::new()),
            );
            Self { device_id, clock, signal, opens, power, power_reads, keeper }
        }

        fn opens(&self) -> Vec<u64> {
            self.opens.lock().unwrap().clone()
        }

        fn open_count(&self) -> usize {
            self.opens.lock().unwrap().len()
        }

        fn set_power(&self, state: Option<DeviceObservedState>) {
            *self.power.lock().unwrap() = state;
        }

        fn power_reads(&self) -> usize {
            self.power_reads.load(Ordering::SeqCst)
        }

        /// Steps through failed opens: each one waits the next delay of the backoff.
        async fn fail_through(&self, delays: usize) {
            let (mut now, mut delay) = (0, 5 * SECOND);
            for _ in 0..delays {
                self.clock.advance_to_sleep_until(now + delay).await;
                now += delay;
                delay = (delay * 2).min(60 * SECOND);
            }
        }
    }

    /// Yields until `condition` holds; the keeper's task runs on the same thread.
    async fn eventually(condition: impl Fn() -> bool) {
        for _ in 0..100_000 {
            if condition() {
                return;
            }
            tokio::task::yield_now().await;
        }
        panic!("Condition never held");
    }

    #[tokio::test]
    async fn failed_opens_wait_5_10_20_40_then_60_s_at_most() {
        let rig = KeeperRig::new();
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 1).await;

        rig.fail_through(6).await;
        eventually(|| rig.open_count() >= 7).await;
        assert_eq!(rig.opens(), [0, 5, 15, 35, 75, 135, 195].map(|seconds| seconds * SECOND));
        rig.keeper.stop_all().await;
    }

    #[tokio::test]
    async fn a_signal_with_the_device_still_there_does_not_cut_a_backoff_wait() {
        let rig = KeeperRig::new();
        rig.set_power(Some(DeviceObservedState::Started));
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 1).await;
        rig.clock.wait_for_pending_sleeps(1).await;

        let reads = rig.power_reads();
        rig.signal.notify();
        // The signal makes the keeper look at the device, which is still there: it goes back to
        // waiting for the same deadline without a try.
        eventually(|| rig.power_reads() > reads).await;
        rig.clock.wait_for_sleep_until(5 * SECOND).await;
        assert_eq!(rig.open_count(), 1);

        rig.clock.advance_to_sleep_until(5 * SECOND).await;
        eventually(|| rig.open_count() >= 2).await;
        rig.keeper.stop_all().await;
    }

    #[tokio::test]
    async fn a_device_back_from_away_tries_at_once_when_its_delay_ran_out_while_away_and_waits_the_rest_otherwise() {
        let rig = KeeperRig::new();
        rig.set_power(Some(DeviceObservedState::Started));
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 1).await;
        rig.clock.wait_for_pending_sleeps(1).await;

        rig.set_power(Some(DeviceObservedState::Unavailable));
        let reads_before = rig.power_reads();
        rig.signal.notify();
        eventually(|| rig.power_reads() >= reads_before + 2).await;
        assert_eq!(rig.open_count(), 1);

        // Away for 6 s, longer than the 5 s delay: back, it tries without waiting more.
        rig.clock.advance_by(6 * SECOND);
        rig.set_power(Some(DeviceObservedState::Started));
        rig.signal.notify();
        eventually(|| rig.open_count() >= 2).await;
        assert_eq!(rig.clock.now(), 6 * SECOND);

        // Fails again (delay 10 s), away and back after 1 s: it still waits the 9 s left.
        rig.clock.wait_for_pending_sleeps(1).await;
        rig.set_power(Some(DeviceObservedState::Unavailable));
        rig.signal.notify();
        let reads_away = rig.power_reads();
        eventually(|| rig.power_reads() > reads_away).await;
        // Read away, it waits for the device to come back.
        rig.clock.wait_for_sleep_until(11 * SECOND).await;
        rig.clock.advance_by(SECOND);
        rig.set_power(Some(DeviceObservedState::Started));
        let reads_back = rig.power_reads();
        rig.signal.notify();
        eventually(|| rig.power_reads() > reads_back).await;
        rig.clock.wait_for_sleep_until(16 * SECOND).await;
        assert_eq!(rig.open_count(), 2);
        rig.clock.advance_to_sleep_until(16 * SECOND).await;
        eventually(|| rig.open_count() >= 3).await;
        rig.keeper.stop_all().await;
    }

    #[tokio::test]
    async fn a_present_device_that_keeps_failing_gives_up_after_10_minutes_with_the_last_code() {
        let rig = KeeperRig::new();
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 1).await;

        rig.fail_through(13).await;
        eventually(|| rig.keeper.entry(&rig.device_id).is_some_and(|entry| entry.state == DeviceUsageState::Failed))
            .await;
        assert_eq!(
            rig.keeper.entry(&rig.device_id).and_then(|entry| entry.failure_code),
            Some(TrailErrorCode::DeviceNotReady)
        );
        assert_eq!(rig.open_count(), 14);
        assert_eq!(rig.clock.pending_sleeps(), 0);
        // Trying again starts the request over.
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 15).await;
        rig.keeper.stop_all().await;
    }

    #[tokio::test]
    async fn time_the_device_is_away_does_not_count_toward_giving_up() {
        let rig = KeeperRig::new();
        rig.set_power(Some(DeviceObservedState::Started));
        rig.keeper.request(&rig.device_id);
        eventually(|| rig.open_count() >= 1).await;

        // Fail for 375 s with the device present (5, 10, 20, 40, then 60 s delays).
        rig.fail_through(9).await;
        eventually(|| rig.open_count() >= 10).await;
        rig.clock.wait_for_pending_sleeps(1).await;

        // The device goes away for far longer than the give-up window.
        rig.set_power(Some(DeviceObservedState::Unavailable));
        let reads_before = rig.power_reads();
        rig.signal.notify();
        eventually(|| rig.power_reads() >= reads_before + 2).await;
        rig.clock.wait_for_pending_sleeps(1).await;
        rig.clock.advance_by(700 * SECOND);
        rig.clock.wait_for_pending_sleeps(1).await;
        let opens_while_away = rig.open_count();

        // It returns and keeps failing: the clock restarts, so one more failure is not the end.
        rig.set_power(Some(DeviceObservedState::Started));
        rig.signal.notify();
        eventually(|| rig.open_count() > opens_while_away).await;
        rig.clock.wait_for_pending_sleeps(1).await;
        assert_ne!(rig.keeper.entry(&rig.device_id).map(|entry| entry.state), Some(DeviceUsageState::Failed));
        rig.keeper.stop_all().await;
    }
}
