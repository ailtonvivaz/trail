//! Device selectors on the REST routes: the runtime's resolver over the live inventory, with the
//! per-session default bindings the daemon keeps for `@session:<instance>:<selector>`.

use crate::state::AppState;
use trail_api::{DeviceDescriptor, ErrorCode, SessionSnapshot, TrailError};
use trail_runtime::{DeviceReferenceCatalog, DeviceSelectionScope};

pub fn not_found(selector: &str) -> TrailError {
    TrailError::new(ErrorCode::DeviceNotFound, "No device matches this selector.").detail("deviceId", selector)
}

/// Fills `reference` on every device (the inventory-scoped short digest).
pub fn assign_references(devices: &mut [DeviceDescriptor]) {
    match DeviceReferenceCatalog::default().references(devices.iter()) {
        Ok(references) => {
            for device in devices.iter_mut() {
                if let Some(reference) = trail_runtime::DeviceId::parse(&device.device_id)
                    .ok()
                    .and_then(|id| references.get(&id))
                {
                    device.reference = reference.clone();
                }
            }
        }
        Err(error) => tracing::warn!(%error, "device references could not be computed"),
    }
}

/// Resolves `selector` to a canonical device id. `started_only`: session-scoped operations need a
/// started device; lifecycle operations name a device in any state.
pub async fn resolve(state: &AppState, selector: &str, started_only: bool) -> Result<String, TrailError> {
    let scope = if started_only { DeviceSelectionScope::Started } else { DeviceSelectionScope::Discovered };
    let devices = crate::routes::device_list(state).await.devices;
    let catalog = DeviceReferenceCatalog::default();
    let mut bindings = state.bindings();
    trail_runtime::resolve_operable_device(selector, scope, &devices, &catalog, &mut *bindings).map(|id| id.as_str().to_string())
}

/// Open sessions as the contract's snapshots.
pub fn session_snapshots(state: &AppState) -> Vec<SessionSnapshot> {
    let mut snapshots: Vec<SessionSnapshot> = state
        .sessions()
        .open_sessions()
        .into_iter()
        .map(|(device_id, session)| SessionSnapshot {
            device_id,
            session_id: session.session_id().to_string(),
            daemon_boot_id: state.boot_id().to_string(),
            generation: session.generation(),
            boot_identity: None,
            state: trail_api::SessionState::Ready,
            readiness: trail_api::SessionReadiness::Ready,
            owners: Vec::new(),
            claims: Vec::new(),
            refcount: 0,
            health: trail_api::SessionHealth::Healthy,
            created_monotonic_nanoseconds: 0,
            idle_since_monotonic_nanoseconds: None,
            last_failure: None,
            stale_release_count: 0,
        })
        .collect();
    snapshots.sort_by(|a, b| a.device_id.cmp(&b.device_id));
    snapshots
}
