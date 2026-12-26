//! `TrailClient::observe` and the one connection every clone of a client shares.

use std::sync::{Arc, Mutex, Weak};

use super::live_connection::{ObservationOpening, TrailLiveConnection, TrailObservationStream};
use super::topic::TrailObservationTopic;
use crate::TrailClient;

/// The reference is weak on purpose: the connection's connector captures the client, which holds
/// this store. Live streams keep the connection alive; when the last one is gone the connection is
/// released and the next `observe` creates a fresh one, so there is no client -> store ->
/// connection -> client cycle.
#[derive(Default)]
pub(crate) struct LiveConnectionStore(Mutex<Weak<TrailLiveConnection>>);

impl LiveConnectionStore {
    fn connection(&self, make: impl FnOnce() -> TrailLiveConnection) -> Arc<TrailLiveConnection> {
        let mut current = self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(connection) = current.upgrade() {
            return connection;
        }
        let created = Arc::new(make());
        *current = Arc::downgrade(&created);
        created
    }
}

impl TrailClient {
    /// Observes one topic on the client's single shared connection to the daemon.
    ///
    /// The connection opens with the first subscription and closes with the last. If it drops, every
    /// stream yields `Stale`, the client reconnects with backoff (re-resolving the daemon, which may
    /// have restarted) and resubscribes from its cursor. The stream ends only when the caller drops
    /// it or the daemon ends the subscription for good. Must be called on a Tokio runtime.
    pub fn observe<V: Send + 'static>(&self, topic: TrailObservationTopic<V>) -> TrailObservationStream<V> {
        let connection = self.live_connections().connection(|| {
            let client = self.clone();
            TrailLiveConnection::new(
                self.client_kind,
                self.client_instance_id.clone(),
                Arc::new(move |factory, path| {
                    let client = client.clone();
                    Box::pin(async move {
                        client
                            .with_ensured_endpoint(|endpoint| {
                                let factory = factory.clone();
                                async move {
                                    let socket = factory.connect(&endpoint, path).await?;
                                    Ok(ObservationOpening { socket, endpoint })
                                }
                            })
                            .await
                    })
                }),
            )
        });
        connection.stream(topic)
    }
}
