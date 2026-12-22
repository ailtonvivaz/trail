//! One XPC connection into a simulator, as the DTUHID transport uses it.

use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;

use crate::native::XpcObject;

/// Injectable so the liveness, reactivation and touchscreen-listing policies are testable without a
/// guest.
#[async_trait]
pub(crate) trait IosSimulatorDtuhidChannel: Send + Sync {
    fn send(&self, message: &XpcObject) -> TrailResult<()>;
    /// Resolves once XPC has handed every earlier message to the peer's port.
    async fn send_barrier(&self);
    /// Sends `message` and returns the peer's reply.
    async fn request(&self, message: XpcObject, timeout: Duration) -> TrailResult<XpcObject>;
    /// True once the peer went away since the last successful liveness reply.
    fn needs_reactivation(&self) -> bool;
    fn mark_activated(&self);
    fn cancel(&self);
}
