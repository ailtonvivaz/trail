//! A handle closed on every exit path of the body that uses it.

use std::future::Future;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailResult};
use trail_runtime::SessionOwnerRequest;

use crate::{RuntimeCoordinator, SessionHandle};

#[async_trait]
pub trait RuntimeCoordinatorTesting {
    /// Opens a Session for `body` and closes its handle however `body` ends. Unlike
    /// `with_session`, the body gets the `SessionHandle` itself, so a test can close it early on
    /// purpose or read lease details. Closing is idempotent.
    async fn with_session_handle<F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        body: F,
    ) -> TrailResult<()>
    where
        F: FnOnce(&SessionHandle) -> Fut + Send,
        Fut: Future<Output = TrailResult<()>> + Send;
}

#[async_trait]
impl RuntimeCoordinatorTesting for RuntimeCoordinator {
    async fn with_session_handle<F, Fut>(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        body: F,
    ) -> TrailResult<()>
    where
        F: FnOnce(&SessionHandle) -> Fut + Send,
        Fut: Future<Output = TrailResult<()>> + Send,
    {
        let handle = self.open_session(device_id, owner).await?;
        let outcome = body(&handle).await;
        handle.close();
        outcome
    }
}
