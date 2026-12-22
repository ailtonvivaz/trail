//! One connection's live network events: its Session lease, its place in the traffic and their
//! single close.

use std::sync::{Arc, Mutex, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::DeviceId;
use trail_network::{
    NetworkEventBroker, NetworkEventDelivery, NetworkEventStreamCloseReason, NetworkEventSubscription,
};
use trail_runtime::SessionSnapshot;
use trail_session::SessionHandle;

use crate::daemon_application_models::{CloseObserver, OpenedSession};

/// What `network.events.opened` tells the client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkEventStreamOpened {
    pub stream_id: String,
    pub traffic_id: String,
    pub session: SessionSnapshot,
}

/// What `network.events.closed` tells the client.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NetworkEventStreamRelease {
    pub stream_id: String,
    pub traffic_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub reason: NetworkEventStreamCloseReason,
}

type Closing = Shared<BoxFuture<'static, NetworkEventStreamRelease>>;

/// The first reason wins and every caller awaits the same close.
pub struct NetworkEventStreamController {
    pub opened: NetworkEventStreamOpened,
    connection_id: String,
    handle: Arc<SessionHandle>,
    broker: Arc<NetworkEventBroker>,
    subscription: NetworkEventSubscription,
    on_close: CloseObserver,
    closing: Mutex<Option<Closing>>,
}

impl NetworkEventStreamController {
    pub fn new(
        connection_id: impl Into<String>,
        stream_id: impl Into<String>,
        opened: OpenedSession,
        broker: Arc<NetworkEventBroker>,
        subscription: NetworkEventSubscription,
        on_close: CloseObserver,
    ) -> Self {
        Self {
            opened: NetworkEventStreamOpened {
                stream_id: stream_id.into(),
                traffic_id: subscription.traffic_id.clone(),
                session: opened.snapshot,
            },
            connection_id: connection_id.into(),
            handle: Arc::new(opened.handle),
            broker,
            subscription,
            on_close,
            closing: Mutex::new(None),
        }
    }

    pub fn connection_id(&self) -> &str {
        &self.connection_id
    }

    /// The stream's next delivery; `None` once its end was read. One reader at a time.
    pub async fn next(&self) -> Option<NetworkEventDelivery> {
        self.subscription.subscriber.next().await
    }

    /// Leaves the traffic and lets go of the lease. The close runs to its end even when the caller
    /// goes away.
    pub async fn close(&self, reason: NetworkEventStreamCloseReason) -> NetworkEventStreamRelease {
        let closing = {
            let mut closing = self.closing.lock().unwrap_or_else(PoisonError::into_inner);
            closing.get_or_insert_with(|| self.start_closing(reason)).clone()
        };
        closing.await
    }

    fn start_closing(&self, reason: NetworkEventStreamCloseReason) -> Closing {
        self.broker.unsubscribe(&self.subscription, reason);
        self.handle.close();
        let release = NetworkEventStreamRelease {
            stream_id: self.opened.stream_id.clone(),
            traffic_id: self.opened.traffic_id.clone(),
            device_id: self.opened.session.device_id.clone(),
            session_id: self.opened.session.session_id.clone(),
            reason,
        };
        let on_close = self.on_close.clone();
        let connection_id = self.connection_id.clone();
        let task = tokio::spawn(async move { on_close(connection_id).await });
        // The task fails only when the runtime is shutting down; the stream is already closed.
        task.map(move |_| release).boxed().shared()
    }
}
