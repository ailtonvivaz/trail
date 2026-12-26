//! Change signals of a device, each under a Session lease of its own.

use std::future::Future;

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;

use super::DaemonRuntimeService;

impl DaemonRuntimeService {
    /// A Session change signal under a lease `owner` opens here, which lives as long as the stream;
    /// dropping it stops the source and releases the lease.
    pub(super) async fn observe_session_signal<F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        open: F,
    ) -> TrailResult<EventStream<()>>
    where
        F: FnOnce(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<EventStream<()>>>,
    {
        let handle = self.runtime.open_session(device_id, owner).await?;
        let changes = open(handle.access().clone()).await?;
        Ok(self.session_signals.relay(device_id, handle, changes))
    }

    /// Ends every Session signal of the device and waits for their leases to go. A stop or a
    /// restart that replaces the Session calls it with the other long owners: the signal ends only
    /// when the Runner channel closes, which waits for these very leases to drain.
    pub async fn close_session_signals(&self, device_id: &DeviceId) {
        self.session_signals.close(device_id).await;
    }
}
