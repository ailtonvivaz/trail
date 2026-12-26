//! Connection-scoped ownership of exactly one Runtime Session handle.

use std::sync::{Arc, Mutex, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::TrailResult;
use trail_runtime::{SessionPingReceipt, SessionSnapshot};
use trail_session::SessionHandle;

use crate::daemon_application_models::{CloseObserver, OpenedSession, SessionHoldRelease, SessionHoldReleaseReason};

type Closing = Shared<BoxFuture<'static, SessionHoldRelease>>;

/// A controller has no acquire or reconnect operation. The first terminal reason wins and every
/// caller awaits the same explicit close.
pub struct SessionHoldController {
    pub connection_id: String,
    pub snapshot: SessionSnapshot,
    handle: Arc<SessionHandle>,
    on_close: CloseObserver,
    closing: Mutex<Option<Closing>>,
}

impl SessionHoldController {
    pub fn new(connection_id: impl Into<String>, opened: OpenedSession, on_close: CloseObserver) -> Self {
        Self {
            connection_id: connection_id.into(),
            snapshot: opened.snapshot,
            handle: Arc::new(opened.handle),
            on_close,
            closing: Mutex::new(None),
        }
    }

    /// Performs the functional readiness check on the exact lease owned by this connection.
    pub async fn ping(&self) -> TrailResult<SessionPingReceipt> {
        self.handle.access().ping().await
    }

    /// The close runs to its end even when the caller goes away.
    pub async fn close(&self, reason: SessionHoldReleaseReason) -> SessionHoldRelease {
        let closing = {
            let mut closing = self.closing.lock().unwrap_or_else(PoisonError::into_inner);
            closing.get_or_insert_with(|| self.start_closing(reason)).clone()
        };
        closing.await
    }

    fn start_closing(&self, reason: SessionHoldReleaseReason) -> Closing {
        let release = SessionHoldRelease {
            connection_id: self.connection_id.clone(),
            device_id: self.handle.access().device_id().clone(),
            session_id: self.handle.access().session_id().to_owned(),
            reason,
        };
        let handle = self.handle.clone();
        let on_close = self.on_close.clone();
        let connection_id = self.connection_id.clone();
        let task = tokio::spawn(async move {
            handle.close();
            on_close(connection_id).await;
        });
        // The task fails only when the runtime is shutting down; the lease ends with it.
        task.map(move |_| release).boxed().shared()
    }
}
