//! Shared daemon state handed to every handler.

use crate::adapter::DeviceAdapter;
use crate::observations::ObservationHub;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use tokio::sync::Notify;

#[derive(Clone)]
pub struct AppState(Arc<Inner>);

struct Inner {
    boot_id: String,
    token: String,
    port: OnceLock<u16>,
    accepting: AtomicBool,
    shutdown: Notify,
    shutdown_requested: AtomicBool,
    adapters: Vec<Arc<dyn DeviceAdapter>>,
    observations: ObservationHub,
    sessions: crate::sessions::SessionRegistry,
    bindings: std::sync::Mutex<std::collections::HashMap<String, trail_runtime::DeviceId>>,
}

impl AppState {
    pub fn new(boot_id: String, token: String, adapters: Vec<Arc<dyn DeviceAdapter>>) -> Self {
        let observations = ObservationHub::new(boot_id.clone());
        Self(Arc::new(Inner {
            boot_id,
            token,
            port: OnceLock::new(),
            accepting: AtomicBool::new(true),
            shutdown: Notify::new(),
            shutdown_requested: AtomicBool::new(false),
            adapters,
            observations,
            sessions: crate::sessions::SessionRegistry::default(),
            bindings: std::sync::Mutex::new(std::collections::HashMap::new()),
        }))
    }
    pub fn boot_id(&self) -> &str { &self.0.boot_id }
    pub fn token(&self) -> &str { &self.0.token }
    pub fn port(&self) -> Option<u16> { self.0.port.get().copied() }
    pub fn set_port(&self, port: u16) {
        if self.0.port.set(port).is_err() {
            tracing::debug!(port, "listener port was already set");
        }
    }
    pub fn accepting(&self) -> bool { self.0.accepting.load(Ordering::Acquire) }
    pub fn adapters(&self) -> &[Arc<dyn DeviceAdapter>] { &self.0.adapters }
    pub fn observations(&self) -> &ObservationHub { &self.0.observations }
    /// `@session:` default bindings (which device each client session last resolved to).
    pub fn bindings(&self) -> std::sync::MutexGuard<'_, std::collections::HashMap<String, trail_runtime::DeviceId>> {
        self.0.bindings.lock().unwrap_or_else(|p| p.into_inner())
    }
    pub fn sessions(&self) -> &crate::sessions::SessionRegistry { &self.0.sessions }

    pub fn adapter_for(&self, device_id: &str) -> Option<Arc<dyn DeviceAdapter>> {
        let namespace = device_id.split(':').next()?;
        self.0.adapters.iter().find(|a| a.namespace() == namespace).cloned()
    }

    /// Starts draining: new work is refused, live channels close, the listener stops.
    /// Idempotent: a second request joins the first.
    pub fn begin_shutdown(&self) {
        self.0.accepting.store(false, Ordering::Release);
        if !self.0.shutdown_requested.swap(true, Ordering::AcqRel) {
            self.0.observations.close_all();
            self.0.shutdown.notify_waiters();
            self.0.shutdown.notify_one();
        }
    }

    pub async fn shutdown_requested(&self) {
        if self.0.shutdown_requested.load(Ordering::Acquire) {
            return;
        }
        self.0.shutdown.notified().await;
    }
}
