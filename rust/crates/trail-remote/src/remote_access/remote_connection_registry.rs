//! The open WebSocket connections of each paired client on the remote listener, so revoking a
//! client closes its live streams at once instead of at their next reconnect.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use tokio::sync::watch;
use uuid::Uuid;

use crate::remote_access::daemon_remote_request::DaemonRemoteRequestCaller;

#[derive(Default)]
struct RegistryState {
    connections: HashMap<String, HashMap<Uuid, watch::Sender<bool>>>,
    /// Clients revoked while this listener runs. A connection whose caller was resolved just before
    /// its client was revoked registers after `disconnect` ran; this catches it.
    revoked: HashSet<String>,
}

/// The paired clients' open connections.
pub struct RemoteConnectionRegistry {
    state: Mutex<RegistryState>,
    this: Weak<RemoteConnectionRegistry>,
}

impl RemoteConnectionRegistry {
    pub fn new() -> Arc<Self> {
        Arc::new_cyclic(|this| Self { state: Mutex::new(RegistryState::default()), this: this.clone() })
    }

    fn state(&self) -> MutexGuard<'_, RegistryState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Registers a remote client's connection so `disconnect` can end it; a connection without a
    /// paired client (or on loopback, without a registry) is not tracked: `None`.
    pub fn track(
        registry: Option<&Arc<Self>>,
        caller: Option<&DaemonRemoteRequestCaller>,
    ) -> Option<RemoteConnectionRegistration> {
        let registry = registry?;
        let client_id = caller?.client.as_ref()?.client_id.clone();
        let id = Uuid::new_v4();
        let (sender, ended) = watch::channel(false);
        let mut state = registry.state();
        if state.revoked.contains(&client_id) {
            sender.send_replace(true);
        } else {
            state.connections.entry(client_id.clone()).or_default().insert(id, sender);
        }
        Some(RemoteConnectionRegistration { registry: registry.this.clone(), client_id, id, ended })
    }

    pub fn disconnect(&self, client_id: &str) {
        let connections = {
            let mut state = self.state();
            state.revoked.insert(client_id.to_owned());
            state.connections.remove(client_id)
        };
        for sender in connections.into_iter().flat_map(HashMap::into_values) {
            sender.send_replace(true);
        }
    }

    pub fn disconnect_all(&self) {
        let connections = std::mem::take(&mut self.state().connections);
        for sender in connections.into_values().flat_map(HashMap::into_values) {
            sender.send_replace(true);
        }
    }

    fn remove(&self, client_id: &str, id: Uuid) {
        let mut state = self.state();
        let Some(connections) = state.connections.get_mut(client_id) else { return };
        connections.remove(&id);
        if connections.is_empty() {
            state.connections.remove(client_id);
        }
    }
}

/// One tracked connection: it ends when its client is revoked or the listener stops, and leaves the
/// registry when dropped.
pub struct RemoteConnectionRegistration {
    registry: Weak<RemoteConnectionRegistry>,
    client_id: String,
    id: Uuid,
    ended: watch::Receiver<bool>,
}

impl RemoteConnectionRegistration {
    /// Whether the connection was ended.
    pub fn is_ended(&self) -> bool {
        *self.ended.borrow()
    }

    /// Resolves once the connection is ended.
    pub async fn ended(&mut self) {
        // The sender lives in the registry until it ends the connection, which sends first.
        let _ = self.ended.wait_for(|ended| *ended).await;
    }
}

impl Drop for RemoteConnectionRegistration {
    fn drop(&mut self) {
        if let Some(registry) = self.registry.upgrade() {
            registry.remove(&self.client_id, self.id);
        }
    }
}
