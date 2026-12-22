//! One warm session per started device, and the FIFO queue that serializes its operations.
//!
//! Every operation on a device takes the device's slot lock (tokio's mutex is fair, so callers
//! run in arrival order), opens the session if there is none, runs, and releases. This is the
//! per-device ownership the Swift runtime gets from one actor per `DeviceSession`: no global
//! lock, and a slow device never blocks another.

use crate::adapter::DeviceSession;
use crate::state::AppState;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use trail_api::{ErrorCode, TrailError};

type Slot = Arc<tokio::sync::Mutex<Option<Arc<dyn DeviceSession>>>>;

#[derive(Default)]
pub struct SessionRegistry {
    slots: Mutex<HashMap<String, Slot>>,
    /// Sessions currently open, readable without waiting for a busy device's queue.
    open: Mutex<HashMap<String, Arc<dyn DeviceSession>>>,
}

impl SessionRegistry {
    fn slot(&self, device_id: &str) -> Slot {
        let mut slots = self.slots.lock().unwrap_or_else(|p| p.into_inner());
        slots.entry(device_id.to_string()).or_default().clone()
    }

    /// Runs `operation` with the device's session, in FIFO order with other operations on it.
    pub async fn run<T, F, Fut>(&self, state: &AppState, device_id: &str, operation: F) -> Result<T, TrailError>
    where
        F: FnOnce(Arc<dyn DeviceSession>) -> Fut,
        Fut: std::future::Future<Output = Result<T, TrailError>>,
    {
        let slot = self.slot(device_id);
        let mut guard = slot.lock().await;
        let session = match guard.as_ref() {
            Some(session) => session.clone(),
            None => {
                let adapter = state.adapter_for(device_id).ok_or_else(|| {
                    TrailError::new(ErrorCode::DeviceNotFound, "No device matches this selector.").detail("deviceId", device_id)
                })?;
                let session = adapter.session(device_id).await?;
                *guard = Some(session.clone());
                self.open.lock().unwrap_or_else(|p| p.into_inner()).insert(device_id.to_string(), session.clone());
                session
            }
        };
        let result = operation(session).await;
        // A session that reports itself gone is dropped, so the next operation reopens it.
        if let Err(error) = &result
            && matches!(error.code, ErrorCode::SessionStale | ErrorCode::DeviceChanged)
        {
            *guard = None;
            self.open.lock().unwrap_or_else(|p| p.into_inner()).remove(device_id);
        }
        result
    }

    /// Forgets the device's session (device stopped).
    pub async fn retire(&self, device_id: &str) {
        let slot = self.slot(device_id);
        slot.lock().await.take();
        self.open.lock().unwrap_or_else(|p| p.into_inner()).remove(device_id);
    }

    /// Sessions open now, for `/v0/sessions` and the `sessions` topic.
    pub fn open_sessions(&self) -> Vec<(String, Arc<dyn DeviceSession>)> {
        let open = self.open.lock().unwrap_or_else(|p| p.into_inner());
        open.iter().map(|(id, s)| (id.clone(), s.clone())).collect()
    }
}
