//! Who uses a device, lease by lease.

use trail_base::DeviceId;
use trail_runtime::SessionOwnerSnapshot;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionLeaseChangeKind {
    Acquired,
    Released,
}

/// A client's lease on a device's Session starting or ending, with who the client is. In process
/// only, for who-uses-the-device (`deviceDrivers`): unlike `RuntimeLifecycleEvent`, which goes to
/// logs and so leaves out the client instance id and name, this is never logged.
///
/// Every lease a Session grants reports `Acquired` once and `Released` once (released by its
/// owner, or with the Session when it retires), synchronously, in order per device.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SessionLeaseChange {
    pub kind: SessionLeaseChangeKind,
    pub device_id: DeviceId,
    pub lease_id: String,
    pub owner: SessionOwnerSnapshot,
    pub timestamp_monotonic_nanoseconds: u64,
}

/// Receives every `SessionLeaseChange`, synchronously from the Session that made it: it must not
/// block or call back into the Runtime.
pub trait SessionLeaseChangeSink: Send + Sync {
    fn record(&self, change: SessionLeaseChange);
}

#[derive(Debug, Clone, Copy, Default)]
pub struct NoopSessionLeaseChangeSink;

impl SessionLeaseChangeSink for NoopSessionLeaseChangeSink {
    fn record(&self, _change: SessionLeaseChange) {}
}
