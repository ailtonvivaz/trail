//! The two rules every device-state change goes through: the person confirmed it, and what the
//! device had is written to the restore ledger BEFORE the change. A trait so the providers' steps
//! are tested with a fake; production is [`IosDeviceSessionChangeGuard`] over the Session's
//! [`DeviceSessionAccess`].

use serde_json::Value;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime};
use trail_runtime::{ConfirmationRequest, SessionCallConfirmation};
use trail_session::DeviceSessionAccess;

pub trait IosDeviceChangeGuarding: Send + Sync {
    /// Returns when the effect was confirmed (this call, or earlier in the Session for a `Session`
    /// scope); fails with `confirmation_required` otherwise. Nothing has changed when it fails.
    fn confirm(&self, request: &ConfirmationRequest) -> TrailResult<()>;
    /// Writes `original` under `key` before the change; the first original of a key is kept. A write
    /// error aborts the change.
    fn record_restore(&self, key: DeviceRestoreKey, original: Value) -> TrailResult<()>;
    /// The provider undid the change itself: the ledger entry goes.
    fn forget_restore(&self, key: &DeviceRestoreKey) -> TrailResult<()>;
}

/// A value as the restore ledger keeps it.
pub(crate) fn restore_value<V: serde::Serialize>(value: &V) -> TrailResult<Value> {
    serde_json::to_value(value).map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "The value to restore could not be encoded; nothing was changed.")
    })
}

/// The Session's confirmation memory and restore ledger, for one lease.
#[derive(Clone)]
pub struct IosDeviceSessionChangeGuard {
    access: DeviceSessionAccess,
}

impl IosDeviceSessionChangeGuard {
    pub fn new(access: &DeviceSessionAccess) -> Self {
        Self { access: access.clone() }
    }
}

impl IosDeviceChangeGuarding for IosDeviceSessionChangeGuard {
    fn confirm(&self, request: &ConfirmationRequest) -> TrailResult<()> {
        self.access.require_confirmation(request, SessionCallConfirmation::is_confirmed())
    }

    fn record_restore(&self, key: DeviceRestoreKey, original: Value) -> TrailResult<()> {
        self.access.record_restore(key, &original, DeviceRestoreLifetime::Session)
    }

    fn forget_restore(&self, key: &DeviceRestoreKey) -> TrailResult<()> {
        self.access.forget_restore(key)
    }
}
