//! One connection's live log follow: its lease, its producer and their single close.

use std::sync::{Arc, Mutex, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::{Buffering, EventStream, TrailResult, event_stream};
use trail_diagnostics::{LogFollowProviderEvent, LogFollowProviderSubscription, LogFollowRequest};
use trail_runtime::SessionSnapshot;
use trail_session::SessionHandle;

use crate::daemon_application_models::{CloseObserver, OpenedLogFollow, SessionHoldRelease, SessionHoldReleaseReason};

type Events = EventStream<TrailResult<LogFollowProviderEvent>>;
type Closing = Shared<BoxFuture<'static, SessionHoldRelease>>;

pub struct LogFollowController {
    pub connection_id: String,
    pub snapshot: SessionSnapshot,
    pub request: LogFollowRequest,
    events: Mutex<Option<Events>>,
    handle: Arc<SessionHandle>,
    subscription: Arc<LogFollowProviderSubscription>,
    on_close: CloseObserver,
    closing: Mutex<Option<Closing>>,
}

impl LogFollowController {
    pub fn new(connection_id: impl Into<String>, opened: OpenedLogFollow, on_close: CloseObserver) -> Self {
        let mut subscription = opened.subscription;
        let (_, ended) = event_stream(Buffering::Unbounded);
        let events = std::mem::replace(&mut subscription.events, ended);
        Self {
            connection_id: connection_id.into(),
            snapshot: opened.session.snapshot,
            request: opened.request,
            events: Mutex::new(Some(events)),
            handle: Arc::new(opened.session.handle),
            subscription: Arc::new(subscription),
            on_close,
            closing: Mutex::new(None),
        }
    }

    /// What the producer follows, for one reader: `None` after the first call.
    pub fn take_events(&self) -> Option<Events> {
        self.events.lock().unwrap_or_else(PoisonError::into_inner).take()
    }

    /// The first reason wins. The close runs to its end even when the caller goes away.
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
        let subscription = self.subscription.clone();
        let handle = self.handle.clone();
        let on_close = self.on_close.clone();
        let connection_id = self.connection_id.clone();
        let task = tokio::spawn(async move {
            subscription.close().await;
            handle.close();
            on_close(connection_id).await;
        });
        // The task fails only when the runtime is shutting down; the lease ends with it.
        task.map(move |_| release).boxed().shared()
    }
}
