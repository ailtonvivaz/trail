//! What the holder of a Session lease operates through, and the handle that ends the lease.

use std::collections::HashSet;
use std::fmt;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use serde::Serialize;
use trail_base::{DeviceId, OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime};
use trail_runtime::{
    ConfirmableEffect, ConfirmationRequest, SessionClaimKind, SessionMutationReceipt, SessionPingReceipt, SessionPingScope,
};

use super::session_slot::{DeferredClose, LeaseGrant, LeaseIdentity, SessionSlot};

/// One lease's way to the device. Every call is fenced by the lease: after the lease is released
/// or its generation retired, calls fail `session_stale`.
#[derive(Clone)]
pub struct DeviceSessionAccess {
    slot: Arc<SessionSlot>,
    lease: LeaseIdentity,
}

impl fmt::Debug for DeviceSessionAccess {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeviceSessionAccess")
            .field("device_id", &self.lease.token.device_id)
            .field("session_id", &self.lease.token.session_id)
            .field("generation", &self.lease.token.ordinal)
            .field("lease_id", &self.lease.lease_id)
            .finish()
    }
}

impl DeviceSessionAccess {
    pub(crate) fn new(slot: Arc<SessionSlot>, lease: LeaseIdentity) -> Self {
        Self { slot, lease }
    }

    pub(crate) fn slot(&self) -> &Arc<SessionSlot> {
        &self.slot
    }

    pub(crate) fn lease(&self) -> &LeaseIdentity {
        &self.lease
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.lease.token.device_id
    }

    pub fn session_id(&self) -> &str {
        &self.lease.token.session_id
    }

    pub fn generation(&self) -> u64 {
        self.lease.token.ordinal
    }

    /// The boot this generation runs on now (a restart inside the Session changes it).
    pub fn boot_identity(&self) -> String {
        self.slot.current_boot_identity(&self.lease.token)
    }

    /// Fails `confirmation_required` unless `confirmed` is true or (scope `Session`) the effect
    /// was confirmed earlier in this Session; a call with `confirmed == true` records it (`Session`
    /// scope only: an `EveryCall` effect is asked again next time).
    pub fn require_confirmation(&self, request: &ConfirmationRequest, confirmed: bool) -> TrailResult<()> {
        self.slot.require_confirmation(request, confirmed, &self.lease)
    }

    /// Effects confirmed in this Session (diagnostic, `session probe`).
    pub fn confirmed_effects(&self) -> HashSet<ConfirmableEffect> {
        self.slot.confirmed_effects(&self.lease)
    }

    /// Writes what the device has now, BEFORE Trail changes it. The first original of a key is
    /// kept. A write error aborts the change: no ledger entry, no change. The connection must
    /// offer `DeviceRestoring`, or the entry could never be undone.
    pub fn record_restore<V: Serialize>(
        &self,
        key: DeviceRestoreKey,
        original: &V,
        lifetime: DeviceRestoreLifetime,
    ) -> TrailResult<()> {
        let data = serde_json::to_vec(original).map_err(|_| {
            TrailError::new(TrailErrorCode::Internal, "The value to restore could not be encoded; nothing was changed.")
        })?;
        self.slot.record_restore(key, data, lifetime, &self.lease)
    }

    /// The provider undid the change itself (the person asked to stop the simulation): the entry
    /// goes.
    pub fn forget_restore(&self, key: &DeviceRestoreKey) -> TrailResult<()> {
        self.slot.forget_restore(key, &self.lease)
    }

    /// Retires this lease's generation, after the mutation it runs when it runs one.
    pub fn invalidate_session(&self, reason: TrailError) {
        self.slot.invalidate_lease(reason, &self.lease);
    }

    pub async fn ping(&self) -> TrailResult<SessionPingReceipt> {
        self.slot.ping(&self.lease, SessionPingScope::Functional).await
    }

    /// Liveness for long holds such as the screen stream: never starts an on-demand Runner.
    pub async fn confirm_lease_readiness(&self) -> TrailResult<SessionPingReceipt> {
        self.slot.ping(&self.lease, SessionPingScope::Lease).await
    }

    /// The Session's clock, for operations built on this access that share its time base.
    pub fn runtime_clock(&self) -> SharedClock {
        self.slot.runtime_clock()
    }

    /// Runs `operation` in order with every other change of this device and returns its receipt.
    /// It runs once and to its end in a task the Session owns, even when this caller stops waiting.
    /// `changes_device == false` for a mutation that leaves the device as it was (a capture saved
    /// to disk), which a running Scenario does not block.
    pub async fn perform_ordered_mutation<F, Fut>(
        &self,
        label: &str,
        changes_device: bool,
        operation: F,
    ) -> TrailResult<SessionMutationReceipt>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<()>> + Send + 'static,
    {
        self.slot.perform_ordered_mutation(&self.lease, label, changes_device, operation).await
    }

    /// Runs `body` on the platform connection of this generation as the trait `C` (written
    /// `dyn Trait`): `capability_unavailable` when the connection does not offer it. A failure
    /// that means the generation is lost retires it.
    pub async fn with_platform_connection<C, T, F, Fut>(&self, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        self.slot.with_platform_connection::<C, T, F, Fut>(&self.lease, body).await
    }
}

type OnClose = Box<dyn FnOnce() + Send>;

/// A lease on a device's Session. `close` ends it; a handle dropped without `close` (its caller
/// went away) ends it once the change it runs, if any, ended, as its caller would have closed it
/// after hearing the outcome.
pub struct SessionHandle {
    slot: Arc<SessionSlot>,
    lease: LeaseIdentity,
    on_close: Mutex<Option<OnClose>>,
    is_closed: AtomicBool,
    access: DeviceSessionAccess,
}

impl fmt::Debug for SessionHandle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SessionHandle")
            .field("lease_id", &self.lease.lease_id)
            .field("closed", &self.is_closed.load(Ordering::Acquire))
            .finish_non_exhaustive()
    }
}

impl SessionHandle {
    pub(crate) fn new(slot: Arc<SessionSlot>, grant: LeaseGrant, on_close: Option<OnClose>) -> Self {
        Self { slot, lease: grant.identity, on_close: Mutex::new(on_close), is_closed: AtomicBool::new(false), access: grant.access }
    }

    pub fn access(&self) -> &DeviceSessionAccess {
        &self.access
    }

    /// Ends the lease. Idempotent.
    pub fn close(&self) {
        if self.is_closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.slot.release(&self.lease);
        let on_close = self.on_close.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(on_close) = on_close {
            on_close();
        }
    }

    /// Runs `operation` holding the claim `kind` on this Session, released when the operation
    /// ends or its caller goes away.
    pub async fn with_claim<T, F, Fut>(&self, kind: SessionClaimKind, operation: F) -> TrailResult<T>
    where
        F: FnOnce(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let claim_id = self.acquire_claim(kind)?;
        let slot = self.slot.clone();
        let lease = self.lease.clone();
        let _release = OnDrop::new(move || slot.release_claim(&claim_id, &lease));
        operation(self.access.clone()).await
    }

    /// Whether the generation this handle leases was retired under it.
    pub fn generation_ended(&self) -> bool {
        !self.slot.generation_is_live(&self.lease)
    }

    pub fn mark_finite_operation(&self) {
        self.slot.mark_finite_operation(&self.lease);
    }

    pub fn acquire_claim(&self, kind: SessionClaimKind) -> TrailResult<String> {
        if self.is_closed.load(Ordering::Acquire) {
            return Err(TrailError::new(TrailErrorCode::SessionStale, "The Session handle is already closed."));
        }
        self.slot.acquire_claim(kind, &self.lease)
    }

    pub fn release_claim(&self, claim_id: &str) {
        self.slot.release_claim(claim_id, &self.lease);
    }
}

impl Drop for SessionHandle {
    fn drop(&mut self) {
        if self.is_closed.swap(true, Ordering::AcqRel) {
            return;
        }
        let slot = self.slot.clone();
        let lease = self.lease.clone();
        let on_close = self.on_close.get_mut().unwrap_or_else(PoisonError::into_inner).take();
        let close: DeferredClose = Box::new(move || {
            slot.release(&lease);
            if let Some(on_close) = on_close {
                on_close();
            }
        });
        if let Some(close) = self.slot.defer_close_until_mutation_ends(&self.lease, close) {
            close();
        }
    }
}
