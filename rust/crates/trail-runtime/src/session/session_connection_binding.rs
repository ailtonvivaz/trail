//! What a Session shows the connection of its own generation, so platform policy that needs the
//! Session (which app is under test, whether the person confirmed) lives in the platform connection
//! without that connection ever holding a lease.

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use trail_base::{Buffering, EventStream, TrailResult, event_stream};

use super::{ConfirmationRequest, DeviceSessionConnection};

type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// The closures answer for the generation the connection was created for: after the generation ends
/// they return the stale-Session error / `None`.
#[derive(Clone)]
pub struct SessionConnectionContext {
    /// The selected application (the app under test), `None` when none is selected. Inside a change,
    /// the one selected by the client that asked for it; it does not cross a spawned task.
    pub selected_application_id: Arc<dyn Fn() -> BoxFuture<Option<String>> + Send + Sync>,
    /// The Session's confirmation: returns when the effect was confirmed earlier in the Session or
    /// on this call, fails with `confirmation_required` otherwise.
    pub require_confirmation: Arc<dyn Fn(ConfirmationRequest) -> BoxFuture<TrailResult<()>> + Send + Sync>,
    /// Signals each time the selected application changes (a device watcher that ranks the app under
    /// test first re-ranks on it without reading the device).
    pub selection_changes: Arc<dyn Fn() -> EventStream<()> + Send + Sync>,
}

impl SessionConnectionContext {
    /// A context whose selection never changes.
    pub fn new(
        selected_application_id: Arc<dyn Fn() -> BoxFuture<Option<String>> + Send + Sync>,
        require_confirmation: Arc<dyn Fn(ConfirmationRequest) -> BoxFuture<TrailResult<()>> + Send + Sync>,
    ) -> Self {
        Self {
            selected_application_id,
            require_confirmation,
            selection_changes: Arc::new(|| {
                let (sender, stream) = event_stream(Buffering::Unbounded);
                sender.finish();
                stream
            }),
        }
    }
}

/// A connection whose policy needs the Session: the Runtime calls `bind_session` once, right after
/// the adapter created the connection and before the readiness fence. Until then the connection must
/// fail closed.
pub trait SessionContextBindingConnection: DeviceSessionConnection {
    fn bind_session(&self, context: SessionConnectionContext);
}

tokio::task_local! {
    static CONFIRMED: bool;
}

/// Whether the person confirmed the operation in flight (CLI `--confirm`, MCP `confirm: true`, the
/// Desktop dialog answered). A surface sets it around the call; the Session's confirmation reads it.
/// It does not cross a spawned task.
pub struct SessionCallConfirmation;

impl SessionCallConfirmation {
    pub fn is_confirmed() -> bool {
        CONFIRMED.try_with(|value| *value).unwrap_or(false)
    }

    pub async fn scope<F: Future>(confirmed: bool, work: F) -> F::Output {
        CONFIRMED.scope(confirmed, work).await
    }
}
