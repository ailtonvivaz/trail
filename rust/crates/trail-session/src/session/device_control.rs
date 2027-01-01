//! Exclusive control of a device by a single agent.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use serde::{Deserialize, Serialize};
use tokio::sync::Notify;
use trail_base::{DeviceId, OwnedTask, SharedClock, SharedIdGenerator, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{SessionClientKind, SessionClientKindExt, SessionOwnerRequest};

use super::session_lease_change::{SessionLeaseChange, SessionLeaseChangeKind, SessionLeaseChangeSink};

/// The single agent (CLI or MCP client) currently holding exclusive control of a device.
///
/// Desktop and Trail Mobile represent the same human and never hold an agent control reservation.
/// While an agent holds control, competing agents receive `device_control_conflict` until the
/// reservation expires after inactivity or the human releases control (Take Over).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceControlHolder {
    #[serde(rename = "clientKind")]
    pub client_kind: SessionClientKind,
    #[serde(rename = "clientInstanceID")]
    pub client_instance_id: String,
    #[serde(rename = "clientName", default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    /// True while the agent holds at least one active Session lease; false during the inactivity
    /// grace after its last lease ended.
    pub active: bool,
    /// Daemon monotonic timestamp when this reservation began; stable while the agent keeps
    /// control.
    #[serde(rename = "sinceMonotonicNanoseconds")]
    pub since_monotonic_nanoseconds: u64,
}

impl DeviceControlHolder {
    /// Human-readable label used in conflict errors (client name when provided, else client kind).
    pub fn display_label(&self) -> String {
        if let Some(name) = self.client_name.as_deref().filter(|name| !name.is_empty()) {
            return name.to_owned();
        }
        match self.client_kind {
            SessionClientKind::Mcp => "MCP client".to_owned(),
            SessionClientKind::Cli => "CLI client".to_owned(),
            other => other.as_str().to_owned(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    client_kind: SessionClientKind,
    client_instance_id: String,
    client_name: Option<String>,
    since: u64,
    /// Tokens for `open_session` calls still waiting for a Session lease.
    pending_tokens: HashSet<String>,
    /// Active Session lease ids currently held by this agent.
    active_lease_ids: HashSet<String>,
    /// Leases that ended before their bind arrived (a retire can release a lease between the
    /// slot's grant and `bind_lease`), with the time each ended; the bind then adds nothing to hold
    /// and counts that end as the lease's release. Only kept while an open is pending, so it never
    /// outlives the opens it could belong to.
    early_released_leases: HashMap<String, u64>,
    /// Monotonic time the agent's latest granted lease ended; `None` until one has. Only a granted
    /// lease's end sets it: an open that fails or is cancelled never moves it.
    last_released_at: Option<u64>,
}

impl Entry {
    fn is_active(&self) -> bool {
        !self.pending_tokens.is_empty() || !self.active_lease_ids.is_empty()
    }

    /// Start of the inactivity grace: the latest lease release, once nothing is active.
    fn grace_started_at(&self) -> Option<u64> {
        if self.is_active() { None } else { self.last_released_at }
    }

    /// An agent that holds nothing and never had a lease end keeps no reservation: its opens all
    /// failed, so the device is free.
    fn holds_reservation(&self) -> bool {
        self.is_active() || self.last_released_at.is_some()
    }

    fn record_release(&mut self, time: u64) {
        self.last_released_at = Some(self.last_released_at.unwrap_or(time).max(time));
    }

    fn holder(&self) -> DeviceControlHolder {
        DeviceControlHolder {
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            client_name: self.client_name.clone(),
            active: self.is_active(),
            since_monotonic_nanoseconds: self.since,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct DeviceRecord {
    holder: Option<Entry>,
    /// Pending tokens that existed when Take Over cleared control; binding or cancelling them must
    /// not re-establish the cleared reservation.
    revoked_pending_tokens: HashSet<String>,
    /// Lease ids that were active when Take Over cleared control; releasing them must not start a
    /// grace period.
    revoked_lease_ids: HashSet<String>,
}

impl DeviceRecord {
    fn is_empty(&self) -> bool {
        self.holder.is_none() && self.revoked_pending_tokens.is_empty() && self.revoked_lease_ids.is_empty()
    }
}

/// What reserving control before an open changed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeviceControlOpening {
    /// The visible holder changed.
    pub changed: bool,
    /// The device was free before this call.
    pub created_new_reservation: bool,
}

/// What releasing control changed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceControlRelease {
    pub previous: Option<DeviceControlHolder>,
    pub changed: bool,
}

/// Pure, clock-driven state machine for single-agent exclusive device control.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceControlState {
    grace_nanoseconds: u64,
    devices: HashMap<DeviceId, DeviceRecord>,
}

impl Default for DeviceControlState {
    fn default() -> Self {
        Self::new(Self::DEFAULT_GRACE_NANOSECONDS)
    }
}

impl DeviceControlState {
    /// How long an agent retains control after its last Session lease ends so consecutive
    /// commands (for example `snapshot` -> think -> `tap`) do not flicker or yield mid-turn.
    pub const DEFAULT_GRACE_NANOSECONDS: u64 = 15_000_000_000;

    pub fn new(grace_nanoseconds: u64) -> Self {
        Self { grace_nanoseconds, devices: HashMap::new() }
    }

    pub fn grace_nanoseconds(&self) -> u64 {
        self.grace_nanoseconds
    }

    fn store(&mut self, device_id: &DeviceId, record: DeviceRecord) {
        if record.is_empty() {
            self.devices.remove(device_id);
        } else {
            self.devices.insert(device_id.clone(), record);
        }
    }

    /// Current controlling agent for `device_id` at `now`, or `None` when free.
    pub fn holder(&self, device_id: &DeviceId, now: u64) -> Option<DeviceControlHolder> {
        let entry = self.devices.get(device_id)?.holder.as_ref()?;
        if let Some(grace_started_at) = entry.grace_started_at()
            && now >= grace_started_at.wrapping_add(self.grace_nanoseconds)
        {
            return None;
        }
        Some(entry.holder())
    }

    /// All devices currently controlled by an agent at `now`.
    pub fn all_holders(&self, now: u64) -> HashMap<DeviceId, DeviceControlHolder> {
        self.devices
            .keys()
            .filter_map(|device_id| self.holder(device_id, now).map(|holder| (device_id.clone(), holder)))
            .collect()
    }

    /// Next monotonic timestamp when a grace period expires, if any device is in grace.
    pub fn next_deadline(&self) -> Option<u64> {
        self.devices
            .values()
            .filter_map(|record| {
                record.holder.as_ref()?.grace_started_at().map(|started| started.wrapping_add(self.grace_nanoseconds))
            })
            .min()
    }

    /// Reserves control for `owner` before a Session opens, or fails `device_control_conflict`
    /// when another agent holds control.
    pub fn begin_opening(
        &mut self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        token: &str,
        now: u64,
    ) -> TrailResult<DeviceControlOpening> {
        if !owner.client_kind.is_agent_control_client() {
            return Ok(DeviceControlOpening { changed: false, created_new_reservation: false });
        }
        self.expire_device(device_id, now);
        let mut record = self.devices.get(device_id).cloned().unwrap_or_default();
        let previous = record.holder.as_ref().map(Entry::holder);

        if let Some(mut existing) = record.holder.take() {
            if existing.client_instance_id != owner.client_instance_id {
                return Err(Self::conflict_error(device_id, &existing.holder()));
            }
            existing.pending_tokens.insert(token.to_owned());
            if let Some(name) = &owner.client_name {
                existing.client_name = Some(name.clone());
            }
            let changed = previous.as_ref() != Some(&existing.holder());
            record.holder = Some(existing);
            self.devices.insert(device_id.clone(), record);
            return Ok(DeviceControlOpening { changed, created_new_reservation: false });
        }

        let created = Entry {
            client_kind: owner.client_kind,
            client_instance_id: owner.client_instance_id.clone(),
            client_name: owner.client_name.clone(),
            since: now,
            pending_tokens: HashSet::from([token.to_owned()]),
            active_lease_ids: HashSet::new(),
            early_released_leases: HashMap::new(),
            last_released_at: None,
        };
        let changed = previous.as_ref() != Some(&created.holder());
        record.holder = Some(created);
        self.devices.insert(device_id.clone(), record);
        Ok(DeviceControlOpening { changed, created_new_reservation: true })
    }

    /// Transfers a pending open token to its granted Session `lease_id`. A lease that already ended
    /// (`lease_released` came first) holds nothing: its end counts as the owner's latest release.
    pub fn bind_lease(&mut self, device_id: &DeviceId, token: &str, lease_id: &str) -> bool {
        let Some(mut record) = self.devices.get(device_id).cloned() else { return false };
        if record.revoked_pending_tokens.remove(token) {
            record.revoked_lease_ids.insert(lease_id.to_owned());
            self.store(device_id, record);
            return false;
        }
        let Some(mut entry) = record.holder.clone().filter(|entry| entry.pending_tokens.contains(token)) else {
            return false;
        };
        let previous = entry.holder();
        entry.pending_tokens.remove(token);
        if let Some(released_at) = entry.early_released_leases.remove(lease_id) {
            entry.record_release(released_at);
        } else {
            entry.active_lease_ids.insert(lease_id.to_owned());
        }
        if entry.pending_tokens.is_empty() {
            entry.early_released_leases.clear();
        }
        let changed = previous != entry.holder();
        record.holder = Some(entry);
        self.devices.insert(device_id.clone(), record);
        changed
    }

    /// Cleans up a pending open that failed or was cancelled before a Session lease was granted.
    /// A failed open never starts, renews, or shortens the grace: once nothing is active, the grace
    /// runs from the agent's latest lease release, or the device is free at once when no lease of
    /// the agent ever ended, whichever open created the reservation and in whatever order the opens
    /// fail.
    pub fn cancel_opening(&mut self, device_id: &DeviceId, token: &str) -> bool {
        let Some(mut record) = self.devices.get(device_id).cloned() else { return false };
        if record.revoked_pending_tokens.remove(token) {
            self.store(device_id, record);
            return false;
        }
        let Some(mut entry) = record.holder.clone().filter(|entry| entry.pending_tokens.contains(token)) else {
            return false;
        };
        let previous = entry.holder();
        entry.pending_tokens.remove(token);
        if entry.pending_tokens.is_empty() {
            entry.early_released_leases.clear();
        }
        record.holder = if entry.holds_reservation() { Some(entry) } else { None };
        let changed = Some(previous) != record.holder.as_ref().map(Entry::holder);
        self.store(device_id, record);
        changed
    }

    /// Records that a Session lease ended; when the controlling agent holds no more active leases,
    /// starts its inactivity grace period.
    pub fn lease_released(&mut self, device_id: &DeviceId, lease_id: &str, now: u64) -> bool {
        let Some(mut record) = self.devices.get(device_id).cloned() else { return false };
        if record.revoked_lease_ids.remove(lease_id) {
            self.store(device_id, record);
            return false;
        }
        let Some(mut entry) = record.holder.clone() else { return false };
        if !entry.active_lease_ids.contains(lease_id) {
            // A release that beat the bind of its own lease: remember it, or the bind would leave a
            // lease nobody releases and the device locked. Without a pending open it is a stale
            // call.
            if !entry.pending_tokens.is_empty() {
                entry.early_released_leases.insert(lease_id.to_owned(), now);
                record.holder = Some(entry);
                self.devices.insert(device_id.clone(), record);
            }
            return false;
        }
        let previous = entry.holder();
        entry.active_lease_ids.remove(lease_id);
        entry.record_release(now);
        let changed = previous != entry.holder();
        record.holder = Some(entry);
        self.devices.insert(device_id.clone(), record);
        changed
    }

    /// Drops a lease that was granted and bound but never handed to its caller (the open was
    /// cancelled right after the grant). Like a failed open, it neither starts nor renews the
    /// grace.
    pub fn abandon_lease(&mut self, device_id: &DeviceId, lease_id: &str) -> bool {
        let Some(mut record) = self.devices.get(device_id).cloned() else { return false };
        if record.revoked_lease_ids.remove(lease_id) {
            self.store(device_id, record);
            return false;
        }
        let Some(mut entry) = record.holder.clone().filter(|entry| entry.active_lease_ids.contains(lease_id)) else {
            return false;
        };
        let previous = entry.holder();
        entry.active_lease_ids.remove(lease_id);
        record.holder = if entry.holds_reservation() { Some(entry) } else { None };
        let changed = Some(previous) != record.holder.as_ref().map(Entry::holder);
        self.store(device_id, record);
        changed
    }

    /// Immediately clears any active agent control reservation on `device_id` (human Take Over or
    /// explicit control release). Does not lock the device for humans.
    pub fn release_control(&mut self, device_id: &DeviceId, now: u64) -> DeviceControlRelease {
        self.expire_device(device_id, now);
        let Some(mut record) = self.devices.get(device_id).cloned() else {
            return DeviceControlRelease { previous: None, changed: false };
        };
        let Some(entry) = record.holder.take() else {
            return DeviceControlRelease { previous: None, changed: false };
        };
        let previous = entry.holder();
        record.revoked_pending_tokens.extend(entry.pending_tokens);
        record.revoked_lease_ids.extend(entry.active_lease_ids);
        self.store(device_id, record);
        DeviceControlRelease { previous: Some(previous), changed: true }
    }

    /// Drops control state for a device that stopped, restarted, or was deleted.
    pub fn device_stopped(&mut self, device_id: &DeviceId) -> bool {
        self.devices.remove(device_id).is_some_and(|record| record.holder.is_some())
    }

    /// Expires all reservations whose inactivity grace elapsed by `now`; returns affected devices.
    pub fn expire(&mut self, now: u64) -> HashSet<DeviceId> {
        let device_ids: Vec<DeviceId> = self.devices.keys().cloned().collect();
        device_ids.into_iter().filter(|device_id| self.expire_device(device_id, now)).collect()
    }

    fn expire_device(&mut self, device_id: &DeviceId, now: u64) -> bool {
        let Some(mut record) = self.devices.get(device_id).cloned() else { return false };
        let Some(grace_started_at) = record.holder.as_ref().and_then(Entry::grace_started_at) else { return false };
        if now < grace_started_at.wrapping_add(self.grace_nanoseconds) {
            return false;
        }
        record.holder = None;
        self.store(device_id, record);
        true
    }

    pub fn conflict_error(device_id: &DeviceId, holder: &DeviceControlHolder) -> TrailError {
        let label = holder.display_label();
        let mut error = TrailError::new(
            TrailErrorCode::DeviceControlConflict,
            format!("{label} is currently using this device. Wait for it to finish, or release control."),
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str())
        .detail("holderInstanceId", holder.client_instance_id.as_str())
        .detail("holderKind", holder.client_kind.as_str())
        .detail("holderActive", if holder.active { "true" } else { "false" });
        if let Some(name) = holder.client_name.as_deref().filter(|name| !name.is_empty()) {
            error = error.detail("holderName", name);
        }
        error.detail(
            "remediation",
            format!(
                "Wait for {label} to finish, or release control with `trail devices control release --device {} --confirm` (MCP: `release_device_control`).",
                device_id.as_str()
            ),
        )
    }
}

/// A reservation taken by `begin_opening`, bound to the lease its open is granted or cancelled.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PendingReservation {
    pub(crate) token: String,
}

struct CoordinatorState {
    control: DeviceControlState,
    /// A subscriber's feed owns its mailbox; the coordinator only points at it, so a feed dropped
    /// leaves nothing behind (pruned on the next change).
    listeners: HashMap<u64, Weak<DeviceControlChangeMailbox>>,
    next_listener_id: u64,
    deadline: Option<(u64, OwnedTask<()>)>,
    stopped: bool,
}

/// Coordinates single-agent exclusive device control across a `RuntimeCoordinator`, with
/// clock-driven inactivity expiry and live change notifications for `/v0/observations`.
pub(crate) struct DeviceControlCoordinator {
    me: Weak<DeviceControlCoordinator>,
    clock: SharedClock,
    id_generator: SharedIdGenerator,
    state: Mutex<CoordinatorState>,
}

impl DeviceControlCoordinator {
    pub(crate) fn new(clock: SharedClock, id_generator: SharedIdGenerator, grace_nanoseconds: u64) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            clock,
            id_generator,
            state: Mutex::new(CoordinatorState {
                control: DeviceControlState::new(grace_nanoseconds),
                listeners: HashMap::new(),
                next_listener_id: 0,
                deadline: None,
                stopped: false,
            }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, CoordinatorState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        let now = self.clock.now();
        let mut state = self.lock();
        let expired = state.control.expire(now);
        if !expired.is_empty() {
            self.notify(&mut state, &expired);
        }
        state.control.holder(device_id, now)
    }

    /// A discard explicitly confirmed by the current agent is allowed. A different
    /// caller, including a human watching the grid, has to take over first.
    pub(crate) fn with_discard_access<T>(
        &self,
        id: &DeviceId,
        caller: Option<&SessionOwnerRequest>,
        withdraw: impl FnOnce() -> T,
    ) -> TrailResult<T> {
        let state = self.lock();
        if let Some(holder) = state.control.holder(id, self.clock.now())
            && !caller.is_some_and(|owner| {
                owner.client_kind == holder.client_kind && owner.client_instance_id == holder.client_instance_id
            })
        {
            return Err(DeviceControlState::conflict_error(id, &holder));
        }
        Ok(withdraw())
    }

    pub(crate) fn all_holders(&self) -> HashMap<DeviceId, DeviceControlHolder> {
        let now = self.clock.now();
        let mut state = self.lock();
        let expired = state.control.expire(now);
        if !expired.is_empty() {
            self.notify(&mut state, &expired);
        }
        state.control.all_holders(now)
    }

    pub(crate) fn begin_opening(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Option<PendingReservation>> {
        if !owner.client_kind.is_agent_control_client() {
            return Ok(None);
        }
        let token = self.id_generator.make_id("control");
        let now = self.clock.now();
        let mut state = self.lock();
        let outcome = state.control.begin_opening(device_id, owner, &token, now)?;
        self.after_change(&mut state, device_id, outcome.changed);
        Ok(Some(PendingReservation { token }))
    }

    pub(crate) fn bind_lease(&self, device_id: &DeviceId, reservation: &PendingReservation, lease_id: &str) {
        let mut state = self.lock();
        let changed = state.control.bind_lease(device_id, &reservation.token, lease_id);
        self.after_change(&mut state, device_id, changed);
    }

    pub(crate) fn cancel_opening(&self, device_id: &DeviceId, reservation: &PendingReservation) {
        let mut state = self.lock();
        let changed = state.control.cancel_opening(device_id, &reservation.token);
        self.after_change(&mut state, device_id, changed);
    }

    pub(crate) fn lease_released(&self, device_id: &DeviceId, lease_id: &str) {
        let now = self.clock.now();
        let mut state = self.lock();
        let changed = state.control.lease_released(device_id, lease_id, now);
        self.after_change(&mut state, device_id, changed);
    }

    pub(crate) fn release_control(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        let now = self.clock.now();
        let mut state = self.lock();
        let outcome = state.control.release_control(device_id, now);
        self.after_change(&mut state, device_id, outcome.changed);
        outcome.previous
    }

    pub(crate) fn device_stopped(&self, device_id: &DeviceId) {
        let mut state = self.lock();
        let changed = state.control.device_stopped(device_id);
        self.after_change(&mut state, device_id, changed);
    }

    fn after_change(&self, state: &mut CoordinatorState, device_id: &DeviceId, changed: bool) {
        if changed {
            self.notify(state, &HashSet::from([device_id.clone()]));
        } else {
            self.schedule_deadline(state);
        }
    }

    /// The devices whose control changed, then every later change, until `stop`. Each read is
    /// every device that changed since the subscriber's previous read, so a subscriber that reads
    /// slowly gets fewer, larger sets and never loses a device.
    pub(crate) fn changes(&self) -> DeviceControlChanges {
        let mailbox = Arc::new(DeviceControlChangeMailbox::default());
        let mut state = self.lock();
        if state.stopped {
            mailbox.finish();
            return DeviceControlChanges { mailbox, coordinator: Weak::new(), listener_id: 0 };
        }
        state.next_listener_id = state.next_listener_id.wrapping_add(1);
        let listener_id = state.next_listener_id;
        state.listeners.insert(listener_id, Arc::downgrade(&mailbox));
        DeviceControlChanges { mailbox, coordinator: self.me.clone(), listener_id }
    }

    pub(crate) fn stop(&self) {
        let (listeners, deadline) = {
            let mut state = self.lock();
            state.stopped = true;
            (std::mem::take(&mut state.listeners), state.deadline.take())
        };
        drop(deadline);
        for mailbox in listeners.values().filter_map(Weak::upgrade) {
            mailbox.finish();
        }
    }

    /// Subscribers still known to the coordinator (tests check that a dropped feed leaves none).
    #[cfg(test)]
    pub(crate) fn listener_count(&self) -> usize {
        self.lock().listeners.len()
    }

    fn remove_listener(&self, listener_id: u64) {
        self.lock().listeners.remove(&listener_id);
    }

    fn expire(&self) {
        let now = self.clock.now();
        let mut state = self.lock();
        // The timer task is the one running this, past its last await: dropping it ends nothing.
        state.deadline = None;
        let changed = state.control.expire(now);
        self.notify(&mut state, &changed);
    }

    fn notify(&self, state: &mut CoordinatorState, changed: &HashSet<DeviceId>) {
        if !changed.is_empty() {
            state.listeners.retain(|_, listener| match listener.upgrade() {
                Some(mailbox) => {
                    mailbox.post(changed);
                    true
                }
                None => false,
            });
        }
        self.schedule_deadline(state);
    }

    fn schedule_deadline(&self, state: &mut CoordinatorState) {
        if state.stopped {
            return;
        }
        let Some(next) = state.control.next_deadline() else {
            state.deadline = None;
            return;
        };
        if state.deadline.as_ref().is_some_and(|(at, _)| *at == next) {
            return;
        }
        let clock = self.clock.clone();
        let coordinator = self.me.clone();
        // Replacing the timer drops the previous one: a nearer deadline, Take Over or stop ends
        // it.
        state.deadline = Some((
            next,
            OwnedTask::spawn(async move {
                clock.sleep_until(next).await;
                if let Some(coordinator) = coordinator.upgrade() {
                    coordinator.expire();
                }
            }),
        ));
    }
}

#[derive(Default)]
struct MailboxState {
    pending: HashSet<DeviceId>,
    finished: bool,
}

/// One subscriber's undelivered control changes: the union of every device changed since its last
/// read, handed over whole on the next read. Posting never blocks and never drops a device, and
/// the pending set is bounded by the number of devices.
#[derive(Default)]
pub(crate) struct DeviceControlChangeMailbox {
    state: Mutex<MailboxState>,
    ready: Notify,
}

impl DeviceControlChangeMailbox {
    fn lock(&self) -> MutexGuard<'_, MailboxState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Adds `changed` to the pending devices, waking the reader if it waits.
    fn post(&self, changed: &HashSet<DeviceId>) {
        if changed.is_empty() {
            return;
        }
        {
            let mut state = self.lock();
            if state.finished {
                return;
            }
            state.pending.extend(changed.iter().cloned());
        }
        self.ready.notify_one();
    }

    /// Ends the feed: devices already pending are still read, then `next` returns `None`.
    fn finish(&self) {
        self.lock().finished = true;
        self.ready.notify_one();
    }

    /// Every device changed since the previous read, waiting for one when none is pending; `None`
    /// once the feed ended.
    async fn next(&self) -> Option<HashSet<DeviceId>> {
        loop {
            let notified = self.ready.notified();
            {
                let mut state = self.lock();
                if !state.pending.is_empty() {
                    return Some(std::mem::take(&mut state.pending));
                }
                if state.finished {
                    return None;
                }
            }
            notified.await;
        }
    }
}

/// A subscriber's feed of devices whose control changed (`RuntimeCoordinator::device_control_changes`).
pub struct DeviceControlChanges {
    mailbox: Arc<DeviceControlChangeMailbox>,
    coordinator: Weak<DeviceControlCoordinator>,
    listener_id: u64,
}

impl DeviceControlChanges {
    /// Every device whose control changed since the previous read; `None` once the Runtime closed.
    pub async fn next(&mut self) -> Option<HashSet<DeviceId>> {
        self.mailbox.next().await
    }
}

impl std::fmt::Debug for DeviceControlChanges {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DeviceControlChanges").field("listener_id", &self.listener_id).finish_non_exhaustive()
    }
}

impl Drop for DeviceControlChanges {
    fn drop(&mut self) {
        if let Some(coordinator) = self.coordinator.upgrade() {
            coordinator.remove_listener(self.listener_id);
        }
    }
}

/// Forwards every Session lease release (including forced session retirement/teardown) to
/// `DeviceControlCoordinator` while passing all lease changes through to the downstream sink.
pub(crate) struct DeviceControlLeaseReleaseSink {
    downstream: Arc<dyn SessionLeaseChangeSink>,
    device_control: Arc<DeviceControlCoordinator>,
}

impl DeviceControlLeaseReleaseSink {
    pub(crate) fn new(
        downstream: Arc<dyn SessionLeaseChangeSink>,
        device_control: Arc<DeviceControlCoordinator>,
    ) -> Self {
        Self { downstream, device_control }
    }
}

impl SessionLeaseChangeSink for DeviceControlLeaseReleaseSink {
    fn record(&self, change: SessionLeaseChange) {
        let release = (change.kind == SessionLeaseChangeKind::Released
            && change.owner.client_kind.is_agent_control_client())
        .then(|| (change.device_id.clone(), change.lease_id.clone()));
        self.downstream.record(change);
        if let Some((device_id, lease_id)) = release {
            self.device_control.lease_released(&device_id, &lease_id);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use trail_base::DeviceNamespace;
    use trail_base::testing::{FakeIdGenerator, FakeRuntimeClock};

    use super::*;

    fn agent(instance: &str) -> SessionOwnerRequest {
        SessionOwnerRequest::new(SessionClientKind::Mcp, instance, "input.tap", format!("corr-{instance}"), None)
            .unwrap()
    }

    fn feed_device(native: &str) -> DeviceId {
        DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap()
    }

    fn coordinator() -> Arc<DeviceControlCoordinator> {
        DeviceControlCoordinator::new(
            Arc::new(FakeRuntimeClock::new(0)),
            Arc::new(FakeIdGenerator::new()),
            DeviceControlState::DEFAULT_GRACE_NANOSECONDS,
        )
    }

    #[tokio::test]
    async fn a_subscriber_that_is_not_reading_still_learns_every_changed_device_however_many_changes_pile_up() {
        for changes_of_b in [15, 16, 17, 64] {
            let (a, b) = (feed_device("FEED-A"), feed_device("FEED-B"));
            let control = coordinator();
            // Subscribed, but nothing reads it until every change has happened.
            let mut feed = control.changes();

            control.begin_opening(&a, &agent("mcp-agent")).unwrap();
            for index in 0..changes_of_b {
                if index % 2 == 0 {
                    control.begin_opening(&b, &agent("mcp-other")).unwrap();
                } else {
                    control.release_control(&b);
                }
            }
            assert_eq!(control.holder(&a).map(|holder| holder.active), Some(true));
            control.stop();

            let mut deliveries = Vec::new();
            while let Some(changed) = feed.next().await {
                deliveries.push(changed);
            }
            // The pending devices are merged into one wake-up, A among them.
            assert_eq!(deliveries, [HashSet::from([a, b])], "{changes_of_b} changes");
        }
    }

    #[tokio::test]
    async fn changes_made_while_the_subscriber_handles_one_arrive_together_on_its_next_read() {
        let (a, b) = (feed_device("FEED-A"), feed_device("FEED-B"));
        let control = coordinator();
        let mut feed = control.changes();

        control.begin_opening(&a, &agent("mcp-agent")).unwrap();
        assert_eq!(feed.next().await, Some(HashSet::from([a.clone()])));
        control.release_control(&a);
        control.begin_opening(&b, &agent("mcp-agent")).unwrap();
        control.release_control(&b);
        assert_eq!(feed.next().await, Some(HashSet::from([a, b])));
        control.stop();
        assert_eq!(feed.next().await, None);
    }

    #[tokio::test]
    async fn a_subscriber_that_stops_reading_and_drops_its_feed_is_forgotten_without_being_cancelled() {
        let a = feed_device("FEED-A");
        let control = coordinator();
        let mut feed = control.changes();
        control.begin_opening(&a, &agent("mcp-agent")).unwrap();
        assert_eq!(feed.next().await, Some(HashSet::from([a.clone()])));
        // A subscriber that stops reading stays registered while its feed lives.
        assert_eq!(control.listener_count(), 1);
        drop(feed);
        // Dropping the feed forgets it at once; the next change has nobody to wake.
        assert_eq!(control.listener_count(), 0);
        control.release_control(&a);
        assert_eq!(control.listener_count(), 0);
        control.stop();
    }

    #[tokio::test]
    async fn a_subscriber_whose_task_is_cancelled_ends_its_feed_and_is_forgotten() {
        let control = coordinator();
        let mut feed = control.changes();
        let count = Arc::new(AtomicUsize::new(0));
        let reader = {
            let count = count.clone();
            tokio::spawn(async move {
                while feed.next().await.is_some() {
                    count.fetch_add(1, Ordering::SeqCst);
                }
            })
        };
        tokio::task::yield_now().await;
        reader.abort();
        assert!(reader.await.is_err_and(|error| error.is_cancelled()));
        assert_eq!(count.load(Ordering::SeqCst), 0);
        assert_eq!(control.listener_count(), 0);
        control.stop();
    }
}
